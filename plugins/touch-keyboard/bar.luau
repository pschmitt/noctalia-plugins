--!nonstrict

local function render(state)
  state = state or {}
  barWidget.render(ui.glyph({
    name = "keyboard",
    size = 16,
    color = state.error and "error" or (state.enabled and "primary" or "on_surface_variant"),
  }))
  barWidget.setTooltip({
    {
      key = noctalia.tr("tooltip.title"),
      value = state.error and noctalia.tr("tooltip.unavailable")
        or (state.enabled and noctalia.tr("tooltip.enabled") or noctalia.tr("tooltip.off")),
    },
    { key = noctalia.tr("tooltip.click"), value = noctalia.tr("tooltip.toggle") },
    { key = noctalia.tr("tooltip.right_click"), value = noctalia.tr("tooltip.dismiss") },
  })
end

noctalia.state.watch("touch_keyboard", render)
render(noctalia.state.get("touch_keyboard"))
