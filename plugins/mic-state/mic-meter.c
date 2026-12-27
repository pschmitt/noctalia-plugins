#include <errno.h>
#include <math.h>
#include <poll.h>
#include <pulse/pulseaudio.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static volatile sig_atomic_t g_running = 1;

static void handle_signal(int sig)
{
    (void)sig;
    g_running = 0;
}

typedef struct {
    const char *source;
    pa_stream *stream;
} MeterApp;

static void stream_read_cb(pa_stream *s, size_t nbytes, void *userdata)
{
    (void)nbytes;
    (void)userdata;

    float peak = 0.0f;
    int got_samples = 0;

    while (pa_stream_readable_size(s) > 0) {
        const void *data = NULL;
        size_t length = 0;
        if (pa_stream_peek(s, &data, &length) < 0) {
            g_running = 0;
            return;
        }
        if (length == 0) {
            break;
        }
        if (data != NULL) {
            const float *samples = (const float *)data;
            size_t count = length / sizeof(float);
            for (size_t i = 0; i < count; i++) {
                float value = fabsf(samples[i]);
                if (value > peak) {
                    peak = value;
                }
            }
            got_samples = 1;
        }
        if (pa_stream_drop(s) < 0) {
            g_running = 0;
            return;
        }
    }

    if (got_samples) {
        if (printf("%.6f\n", peak) < 0 || fflush(stdout) == EOF) {
            g_running = 0;
        }
    }
}

static void stream_state_cb(pa_stream *s, void *userdata)
{
    (void)userdata;
    switch (pa_stream_get_state(s)) {
    case PA_STREAM_FAILED:
    case PA_STREAM_TERMINATED:
        g_running = 0;
        break;
    default:
        break;
    }
}

static void context_state_cb(pa_context *c, void *userdata)
{
    MeterApp *app = (MeterApp *)userdata;
    switch (pa_context_get_state(c)) {
    case PA_CONTEXT_READY: {
        const pa_sample_spec spec = {
            .format = PA_SAMPLE_FLOAT32NE,
            .rate = 48000,
            .channels = 1,
        };
        const pa_buffer_attr attr = {
            .maxlength = (uint32_t)-1,
            .tlength = (uint32_t)-1,
            .prebuf = (uint32_t)-1,
            .minreq = (uint32_t)-1,
            .fragsize = 3200 * sizeof(float),
        };
        pa_stream *stream = pa_stream_new(c, "Peak meter", &spec, NULL);
        if (!stream) {
            g_running = 0;
            return;
        }
        app->stream = stream;
        pa_stream_set_read_callback(stream, stream_read_cb, app);
        pa_stream_set_state_callback(stream, stream_state_cb, app);
        if (pa_stream_connect_record(stream, app->source, &attr,
                                     PA_STREAM_ADJUST_LATENCY | PA_STREAM_DONT_MOVE) < 0) {
            g_running = 0;
        }
        break;
    }
    case PA_CONTEXT_FAILED:
    case PA_CONTEXT_TERMINATED:
        g_running = 0;
        break;
    default:
        break;
    }
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: noctalia-mic-meter SOURCE LEASE\n");
        return 2;
    }

    const char *source = argv[1];
    const char *lease = argv[2];

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, handle_signal);
    signal(SIGINT, handle_signal);

    pa_mainloop *ml = pa_mainloop_new();
    if (!ml) {
        fprintf(stderr, "microphone meter: failed to allocate mainloop\n");
        return 1;
    }

    pa_context *ctx = pa_context_new(pa_mainloop_get_api(ml), "Noctalia microphone meter");
    if (!ctx) {
        pa_mainloop_free(ml);
        fprintf(stderr, "microphone meter: failed to allocate context\n");
        return 1;
    }

    MeterApp app = {
        .source = source,
        .stream = NULL,
    };
    pa_context_set_state_callback(ctx, context_state_cb, &app);
    if (pa_context_connect(ctx, NULL, PA_CONTEXT_NOFLAGS, NULL) < 0) {
        fprintf(stderr, "microphone meter: %s\n", pa_strerror(pa_context_errno(ctx)));
        pa_context_unref(ctx);
        pa_mainloop_free(ml);
        return 1;
    }

    /* Non-blocking mainloop iteration with a 100 ms timeout so a suspended or
     * corked PipeWire source never hangs the helper past lease removal or
     * parent pipe teardown. */
    while (g_running) {
        if (access(lease, F_OK) != 0) {
            break;
        }
        struct pollfd pfd = {
            .fd = STDOUT_FILENO,
            .events = 0,
            .revents = 0,
        };
        if (poll(&pfd, 1, 0) > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
            break;
        }
        if (pa_mainloop_prepare(ml, 100000) < 0) {
            break;
        }
        if (pa_mainloop_poll(ml) < 0) {
            if (errno == EINTR && g_running) {
                continue;
            }
            break;
        }
        if (pa_mainloop_dispatch(ml) < 0) {
            break;
        }
    }

    if (app.stream) {
        pa_stream_disconnect(app.stream);
        pa_stream_unref(app.stream);
    }
    pa_context_disconnect(ctx);
    pa_context_unref(ctx);
    pa_mainloop_free(ml);
    return 0;
}
