--!nonstrict

-- A deliberately small YAML subset for the user-facing HA layout file.
-- The file is meant to be easy to maintain by hand, not to be a general YAML
-- implementation: entities, sections, booleans, labels, conditions, automation
-- notifications, per-media
-- player remotes, panel control actions, bar control actions, and small
-- display-state overrides/templates are all we need.

local M = {}

local function trim(value)
  return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function scalar(value)
  value = trim(value)
  if value:sub(1, 1) == "[" and value:sub(-1) == "]" then
    local values = {}
    for item in value:sub(2, -2):gmatch("[^,]+") do values[#values + 1] = scalar(item) end
    return values
  end
  if value == "true" then return true end
  if value == "false" then return false end
  if value == "null" or value == "~" then return nil end

  if value:sub(1, 1) == '"' then
    local decoded = noctalia.json.decode(value)
    if type(decoded) == "string" then return decoded end
  elseif value:sub(1, 1) == "'" and value:sub(-1) == "'" then
    return value:sub(2, -2):gsub("''", "'")
  end
  return value
end

local function addUnique(list, value)
  if type(value) ~= "string" or value == "" then return end
  for _, existing in ipairs(list) do
    if existing == value then return end
  end
  list[#list + 1] = value
end

local function isBarAction(key)
  return key == "left_click" or key == "right_click" or key == "middle_click"
    or key == "scroll_up" or key == "scroll_down"
end

local function positionList(value)
  local values = scalar(value)
  if type(values) ~= "table" then return nil end
  local result = {}
  for _, item in ipairs(values) do
    local position = tonumber(item)
    if position ~= nil then
      position = math.max(0, math.min(100, math.floor(position + 0.5)))
      local duplicate = false
      for _, existing in ipairs(result) do
        if existing == position then
          duplicate = true
          break
        end
      end
      if not duplicate then result[#result + 1] = position end
    end
  end
  return #result > 0 and result or nil
end

local function panelControlList(value)
  local values = scalar(value)
  if type(values) ~= "table" then return nil end
  local result = {}
  for _, item in ipairs(values) do
    if type(item) == "string" and item ~= "" then
      result[#result + 1] = { service = item }
    elseif type(item) == "table" and type(item.service) == "string" and item.service ~= "" then
      result[#result + 1] = item
    end
  end
  return result
end

local function setField(object, key, value)
  if key == "name" or key == "title" then
    if type(value) == "string" then object.name = value end
  elseif key == "collapsed" then
    object.collapsed = value == true
  elseif key == "entity" then
    addUnique(object.entities, value)
  elseif key == "state_attr" then
    if type(value) == "string" and value ~= "" then object.state_attr = value end
  elseif key == "remote" then
    if type(value) == "string" and value ~= "" then object.remote = value end
  end
end

function M.parse(text)
  local result = { entities = {}, entity_conditions = {}, entity_remotes = {}, panel_controls = {}, domain_controls = {}, sections = {}, labels = {}, icons = {}, state_attributes = {}, state_templates = {}, favorite_positions = {}, bar_items = {}, bar_icon = nil, bar_target = nil, bar_actions = {}, automations = {}, attention = {} }
  local mode = nil
  local section = nil
  local subsection = nil
  local entityEntry = nil
  local sectionEntityEntry = nil
  local panelControlEntry = nil
  local customizationDomain = nil
  local labelEntity = nil
  local barItem = nil
  local automationEntry = nil
  local automationTrigger = nil
  local automationAction = nil
  local attentionRule = nil

  for rawLine in tostring(text or ""):gmatch("[^\n]+") do
    rawLine = rawLine:gsub("\r$", "")
    local content = rawLine:gsub("^ +", "")
    if content ~= "" and content:sub(1, 1) ~= "#" then
      local indent = #rawLine - #content

      if indent == 0 then
        local key, inline = content:match("^([%w_]+):%s*(.*)$")
        mode = key
        subsection = nil
        entityEntry = nil
        sectionEntityEntry = nil
        panelControlEntry = nil
        customizationDomain = nil
        labelEntity = nil
        barItem = nil
        automationEntry = nil
        automationTrigger = nil
        automationAction = nil
        attentionRule = nil
        if key == "entities" then
          if inline ~= "" then addUnique(result.entities, scalar(inline)) end
        elseif key == "bar_icon" then
          local icon = scalar(inline)
          if type(icon) == "string" and icon ~= "" then result.bar_icon = icon end
        elseif key == "sections" then
          -- The sequence follows on subsequent indented lines.
        elseif key == "bar" then
          -- Configurable status widgets, independent of the panel entity list.
        elseif key == "automations" then
          -- State-triggered Noctalia actions follow below.
        elseif key == "labels" then
          -- Labels are parsed as an indented key/value mapping below.
        end
      elseif mode == "entities" and indent == 2 then
        local value = content:match("^%-%s+(.+)$")
        local id = value and (value:match("^entity_id:%s*(.+)$") or value:match("^id:%s*(.+)$"))
        if id then
          id = scalar(id)
          addUnique(result.entities, id)
          entityEntry = { id = id, when = {} }
          result.entity_conditions[id] = entityEntry.when
          subsection = nil
          panelControlEntry = nil
        else
          entityEntry = nil
          addUnique(result.entities, value and scalar(value) or nil)
        end
      elseif mode == "entities" and entityEntry and indent == 4 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "conditions" or key == "if" then
          subsection = "entity_when"
        elseif key == "entity_id" or key == "id" then
          -- The entity id is normally on the sequence item (`- entity_id: ...`).
          entityEntry.id = scalar(value)
        elseif key == "state_attr" then
          local attr = scalar(value)
          if type(attr) == "string" and attr ~= "" then result.state_attributes[entityEntry.id] = attr end
        elseif key == "state_template" then
          local template = scalar(value)
          if type(template) == "string" and template ~= "" then result.state_templates[entityEntry.id] = template end
        elseif key == "remote" then
          local remote = scalar(value)
          if type(remote) == "string" and remote ~= "" then result.entity_remotes[entityEntry.id] = remote end
        elseif key == "bar_target" then
          if scalar(value) == true then result.bar_target = entityEntry.id end
        elseif key == "bar_actions" then
          subsection = "bar_actions"
        elseif key == "panel_controls" or key == "controls" then
          subsection = "panel_controls"
          local controls = panelControlList(value)
          if controls then
            result.panel_controls[entityEntry.id] = controls
          elseif trim(value) == "" then
            result.panel_controls[entityEntry.id] = {}
          end
        elseif key == "favorite_positions" or key == "cover_positions" then
          local positions = positionList(value)
          if positions then result.favorite_positions[entityEntry.id] = positions end
        end
      elseif mode == "entities" and entityEntry and subsection == "bar_actions" and indent == 6 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if isBarAction(key) then
          local action = scalar(value)
          if type(action) == "string" and action ~= "" then result.bar_actions[key] = action end
        end
      elseif mode == "entities" and entityEntry and subsection == "panel_controls" and indent == 6 then
        local inline = content:match("^%-%s*(.*)$")
        if inline then
          panelControlEntry = nil
          local control = {}
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key then
            if key == "service" or key == "action" then control.service = scalar(value) end
          else
            control.service = scalar(inline)
          end
          if type(control.service) == "string" and control.service ~= "" then
            if not result.panel_controls[entityEntry.id] then result.panel_controls[entityEntry.id] = {} end
            result.panel_controls[entityEntry.id][#result.panel_controls[entityEntry.id] + 1] = control
            panelControlEntry = control
          end
        end
      elseif mode == "entities" and entityEntry and panelControlEntry and subsection == "panel_controls" and indent == 8 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "service" or key == "action" then
          panelControlEntry.service = scalar(value)
        elseif key == "glyph" or key == "tooltip" then
          local textValue = scalar(value)
          if type(textValue) == "string" and textValue ~= "" then panelControlEntry[key] = textValue end
        elseif key == "data" or key == "service_data" then
          local data = scalar(value)
          if type(data) == "string" then data = noctalia.json.decode(data) end
          if type(data) == "table" then panelControlEntry.data = data end
        end
      elseif mode == "entities" and entityEntry and subsection == "entity_when" and indent == 6 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "entity" or key == "state" or key == "not" or key == "for" then
          entityEntry.when[key] = scalar(value)
        end
      elseif mode == "sections" and indent == 2 then
        local inline = content:match("^%-%s*(.*)$")
        section = { name = "", collapsed = false, entities = {} }
        sectionEntityEntry = nil
        result.sections[#result.sections + 1] = section
        subsection = nil
        if inline and inline ~= "" then
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key then setField(section, key, scalar(value)) end
        end
      elseif mode == "sections" and section and indent == 4 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "entities" then
          subsection = "entities"
        elseif key == "conditions" or key == "if" then
          subsection = "section_when"
        elseif key then
          subsection = nil
          setField(section, key, scalar(value))
        end
      elseif mode == "sections" and section
        and (subsection == "entities" or subsection == "section_entity_when"
          or subsection == "section_entity_bar_actions" or subsection == "section_entity_panel_controls")
        and indent == 6 then
        local value = content:match("^%-%s+(.+)$")
        local id = value and (value:match("^entity_id:%s*(.+)$") or value:match("^id:%s*(.+)$"))
        if id then
          id = scalar(id)
          addUnique(section.entities, id)
          sectionEntityEntry = { id = id }
          panelControlEntry = nil
          -- Keep the sequence subsection active so the next `- ...` item is
          -- still recognized after this mapping's extra fields.
          subsection = "entities"
        else
          sectionEntityEntry = nil
          panelControlEntry = nil
          subsection = "entities"
          addUnique(section.entities, value and scalar(value) or nil)
        end
      elseif mode == "sections" and section and sectionEntityEntry
        and (subsection == "entities" or subsection == "section_entity_when"
          or subsection == "section_entity_bar_actions" or subsection == "section_entity_panel_controls")
        and indent == 8 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "conditions" or key == "if" then
          sectionEntityEntry.when = {}
          result.entity_conditions[sectionEntityEntry.id] = sectionEntityEntry.when
          subsection = "section_entity_when"
        elseif key == "state_attr" then
          subsection = "entities"
          local attr = scalar(value)
          if type(attr) == "string" and attr ~= "" then result.state_attributes[sectionEntityEntry.id] = attr end
        elseif key == "state_template" then
          subsection = "entities"
          local template = scalar(value)
          if type(template) == "string" and template ~= "" then result.state_templates[sectionEntityEntry.id] = template end
        elseif key == "remote" then
          subsection = "entities"
          local remote = scalar(value)
          if type(remote) == "string" and remote ~= "" then result.entity_remotes[sectionEntityEntry.id] = remote end
        elseif key == "bar_target" then
          subsection = "entities"
          if scalar(value) == true then result.bar_target = sectionEntityEntry.id end
        elseif key == "bar_actions" then
          subsection = "section_entity_bar_actions"
        elseif key == "panel_controls" or key == "controls" then
          subsection = "section_entity_panel_controls"
          panelControlEntry = nil
          local controls = panelControlList(value)
          if controls then
            result.panel_controls[sectionEntityEntry.id] = controls
          elseif trim(value) == "" then
            result.panel_controls[sectionEntityEntry.id] = {}
          end
        elseif key == "favorite_positions" or key == "cover_positions" then
          subsection = "entities"
          local positions = positionList(value)
          if positions then result.favorite_positions[sectionEntityEntry.id] = positions end
        end
      elseif mode == "sections" and section and sectionEntityEntry
        and subsection == "section_entity_when" and indent == 10 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "entity" or key == "state" or key == "not" or key == "for" then
          sectionEntityEntry.when = sectionEntityEntry.when or {}
          result.entity_conditions[sectionEntityEntry.id] = sectionEntityEntry.when
          sectionEntityEntry.when[key] = scalar(value)
        end
      elseif mode == "sections" and section and sectionEntityEntry
        and subsection == "section_entity_bar_actions" and indent == 10 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if isBarAction(key) then
          local action = scalar(value)
          if type(action) == "string" and action ~= "" then result.bar_actions[key] = action end
        end
      elseif mode == "sections" and section and sectionEntityEntry
        and subsection == "section_entity_panel_controls" and indent == 10 then
        local inline = content:match("^%-%s*(.*)$")
        if inline then
          panelControlEntry = nil
          local control = {}
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key then
            if key == "service" or key == "action" then control.service = scalar(value) end
          else
            control.service = scalar(inline)
          end
          if type(control.service) == "string" and control.service ~= "" then
            if not result.panel_controls[sectionEntityEntry.id] then result.panel_controls[sectionEntityEntry.id] = {} end
            result.panel_controls[sectionEntityEntry.id][#result.panel_controls[sectionEntityEntry.id] + 1] = control
            panelControlEntry = control
          end
        end
      elseif mode == "sections" and section and sectionEntityEntry and panelControlEntry
        and subsection == "section_entity_panel_controls" and indent == 12 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "service" or key == "action" then
          panelControlEntry.service = scalar(value)
        elseif key == "glyph" or key == "tooltip" then
          local textValue = scalar(value)
          if type(textValue) == "string" and textValue ~= "" then panelControlEntry[key] = textValue end
        elseif key == "data" or key == "service_data" then
          local data = scalar(value)
          if type(data) == "string" then data = noctalia.json.decode(data) end
          if type(data) == "table" then panelControlEntry.data = data end
        end
      elseif mode == "customization" and indent == 2 then
        customizationDomain = content:match("^([%w_]+):%s*$")
        subsection = nil
      elseif mode == "customization" and customizationDomain and indent == 4 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "panel_controls" or key == "controls" then
          subsection = "domain_panel_controls"
          local controls = panelControlList(value)
          if controls then
            result.domain_controls[customizationDomain] = controls
          elseif trim(value) == "" then
            result.domain_controls[customizationDomain] = {}
          end
        end
      elseif mode == "customization" and customizationDomain
        and subsection == "domain_panel_controls" and indent == 6 then
        local inline = content:match("^%-%s*(.*)$")
        if inline then
          panelControlEntry = nil
          local control = {}
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key then
            if key == "service" or key == "action" then control.service = scalar(value) end
          else
            control.service = scalar(inline)
          end
          if type(control.service) == "string" and control.service ~= "" then
            if not result.domain_controls[customizationDomain] then result.domain_controls[customizationDomain] = {} end
            result.domain_controls[customizationDomain][#result.domain_controls[customizationDomain] + 1] = control
            panelControlEntry = control
          end
        end
      elseif mode == "customization" and customizationDomain and panelControlEntry
        and subsection == "domain_panel_controls" and indent == 8 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "service" or key == "action" then
          panelControlEntry.service = scalar(value)
        elseif key == "glyph" or key == "tooltip" then
          local textValue = scalar(value)
          if type(textValue) == "string" and textValue ~= "" then panelControlEntry[key] = textValue end
        elseif key == "data" or key == "service_data" then
          local data = scalar(value)
          if type(data) == "string" then data = noctalia.json.decode(data) end
          if type(data) == "table" then panelControlEntry.data = data end
        end
      elseif mode == "sections" and section and subsection == "section_when" and indent == 6 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "entity" or key == "state" or key == "not" or key == "for" then
          section.when = section.when or {}
          section.when[key] = scalar(value)
        end
      elseif mode == "bar" and indent == 2 then
        local inline = content:match("^%-%s*(.*)$")
        if inline then
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key == "entity_id" or key == "id" then
            local id = scalar(value)
            if type(id) == "string" and id ~= "" then
              barItem = { entity_id = id, widget = "text", color = nil, position = "top_right" }
              result.bar_items[#result.bar_items + 1] = barItem
              subsection = nil
            end
          end
        end
      elseif mode == "automations" and indent == 2 then
        local inline = content:match("^%-%s*(.*)$")
        if inline then
          automationEntry = { alias = "", triggers = {}, actions = {} }
          result.automations[#result.automations + 1] = automationEntry
          automationTrigger = nil
          automationAction = nil
          subsection = nil
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key == "alias" or key == "id" then automationEntry.alias = scalar(value) end
        else
          automationEntry = nil
          automationTrigger = nil
          automationAction = nil
        end
      elseif mode == "automations" and automationEntry and indent == 4 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "alias" or key == "id" then
          automationEntry.alias = scalar(value)
        elseif key == "trigger" or key == "triggers" then
          subsection = "automation_triggers"
          automationTrigger = nil
        elseif key == "action" or key == "actions" then
          subsection = "automation_actions"
          automationAction = nil
        end
      elseif mode == "automations" and automationEntry and indent == 6 then
        local inline = content:match("^%-%s*(.*)$")
        if inline and subsection == "automation_triggers" then
          automationTrigger = {}
          automationEntry.triggers[#automationEntry.triggers + 1] = automationTrigger
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key then automationTrigger[key] = scalar(value) end
        elseif inline and (subsection == "automation_actions" or subsection == "automation_action_data") then
          subsection = "automation_actions"
          automationAction = { service = "", data = {} }
          automationEntry.actions[#automationEntry.actions + 1] = automationAction
          local key, value = inline:match("^([%w_]+):%s*(.*)$")
          if key == "service" or key == "action" then automationAction.service = scalar(value) end
        end
      elseif mode == "automations" and automationEntry and automationTrigger
        and subsection == "automation_triggers" and indent == 8 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "platform" or key == "entity_id" or key == "from" or key == "to" then
          automationTrigger[key] = scalar(value)
        end
      elseif mode == "automations" and automationEntry and automationAction
        and subsection == "automation_actions" and indent == 8 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "service" or key == "action" then
          automationAction.service = scalar(value)
        elseif key == "data" then
          subsection = "automation_action_data"
        elseif key == "title" or key == "message" then
          automationAction.data[key] = scalar(value)
        end
      elseif mode == "automations" and automationEntry and automationAction
        and subsection == "automation_action_data" and indent == 10 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "title" or key == "message" then
          automationAction.data[key] = scalar(value)
        end
      elseif mode == "bar" and barItem and indent == 4 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "conditions" or key == "if" then
          barItem.conditions = {}
          subsection = "bar_when"
        elseif key == "state_template" then
          local template = scalar(value)
          if type(template) == "string" and template ~= "" then result.state_templates[barItem.entity_id] = template end
        elseif key == "total_entity_id" then
          local id = scalar(value)
          if type(id) == "string" and id ~= "" then barItem.total_entity_id = id end
        elseif key == "details" then
          local ids = scalar(value)
          if type(ids) == "string" and ids ~= "" then ids = { ids } end
          if type(ids) == "table" and #ids > 0 then barItem.details = ids end
        elseif key == "total_unit" then
          local unit = scalar(value)
          if type(unit) == "string" and unit ~= "" then barItem.total_unit = unit end
        elseif key == "state_format" then
          local format = scalar(value)
          if format == "short_duration" then barItem.state_format = format end
        elseif key == "icon" then
          local icon = scalar(value)
          if type(icon) == "string" and icon ~= "" then barItem.icon = icon end
        elseif key == "widget" or key == "type" then
          local widget = scalar(value)
          if widget == "text" or widget == "progress" or widget == "badge" or widget == "icon" then barItem.widget = widget end
        elseif key == "color" then
          local color = scalar(value)
          if type(color) == "string" and color ~= "" then barItem.color = color end
        elseif key == "position" then
          local position = scalar(value)
          if position == "top_left" or position == "top_right" or position == "bottom_left" or position == "bottom_right" then
            barItem.position = position
          end
        end
      elseif mode == "bar" and barItem and subsection == "bar_when" and indent == 6 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "entity" or key == "state" or key == "not" or key == "for" then
          barItem.conditions[key] = scalar(value)
        end
      elseif mode == "attention" and (indent == 2 or indent == 4) then
        local inline = indent == 2 and content:match("^%-%s*(.*)$") or nil
        if inline then
          attentionRule = {}
          result.attention[#result.attention + 1] = attentionRule
        end
        local key, value = (inline or content):match("^([%w_]+):%s*(.*)$")
        if attentionRule and key then attentionRule[key] = scalar(value) end
      elseif mode == "labels" and indent == 2 then
        local key, value = content:match("^([^:]+):%s*(.*)$")
        if key and value ~= "" then
          local label = scalar(value)
          if type(label) == "string" and label ~= "" then result.labels[trim(key)] = label end
        end
      elseif mode == "homeassistant" and indent == 2 then
        local key = content:match("^([%w_]+):%s*$")
        if key == "customize" then subsection = "customize" end
      elseif mode == "homeassistant" and subsection == "customize" and indent == 4 then
        local key = content:match("^([^:]+):%s*")
        if key then
          labelEntity = trim(key)
        end
      elseif mode == "homeassistant" and subsection == "customize" and labelEntity and indent == 6 then
        local key, value = content:match("^([%w_]+):%s*(.*)$")
        if key == "friendly_name" or key == "icon" then
          local label = scalar(value)
          if type(label) == "string" and label ~= "" then
            if key == "friendly_name" then result.labels[labelEntity] = label else result.icons[labelEntity] = label end
          end
        end
      end
    end
  end

  local validSections = {}
  for _, candidate in ipairs(result.sections) do
    -- Keep empty named sections: the editor can create a category before
    -- moving entities into it, and the state overlay must preserve that.
    if candidate.name ~= "" then
      validSections[#validSections + 1] = candidate
      for _, entityId in ipairs(candidate.entities) do addUnique(result.entities, entityId) end
    end
  end
  result.sections = validSections
  for entityId, condition in pairs(result.entity_conditions) do
    if type(condition) ~= "table" or condition.entity == nil or condition.state == nil then
      result.entity_conditions[entityId] = nil
    end
  end
  for _, item in ipairs(result.bar_items) do
    if type(item.conditions) ~= "table" or item.conditions.entity == nil or item.conditions.state == nil then
      item.conditions = nil
    end
  end
  return result
end

local function quote(value)
  if type(value) == "table" then
    local values = {}
    for _, item in ipairs(value) do values[#values + 1] = quote(item) end
    return "[" .. table.concat(values, ", ") .. "]"
  end
  return noctalia.json.encode(tostring(value or ""))
end

function M.serialize(layout)
  local lines = {
    "# Home Assistant entities and panel layout.",
    "# This file is the writable Noctalia state overlay; edit the declarative",
    "# base at ~/.config/noctalia/ha.yaml instead when using Home Manager.",
  }
  if layout.bar_icon then lines[#lines + 1] = "bar_icon: " .. quote(layout.bar_icon) end
  lines[#lines + 1] = "entities:"
  for _, entityId in ipairs(layout.entities or {}) do
    local condition = layout.entity_conditions and layout.entity_conditions[entityId]
    local stateAttr = layout.state_attributes and layout.state_attributes[entityId]
    local stateTemplate = layout.state_templates and layout.state_templates[entityId]
    local remote = layout.entity_remotes and layout.entity_remotes[entityId]
    local favoritePositions = layout.favorite_positions and layout.favorite_positions[entityId]
    local panelControls = layout.panel_controls and layout.panel_controls[entityId]
    local barTarget = layout.bar_target == entityId
    local barActions = barTarget and (layout.bar_actions or {}) or {}
    local hasBarActions = next(barActions) ~= nil
    if (condition and condition.entity and condition.state ~= nil) or stateAttr or stateTemplate or remote or favoritePositions or panelControls or barTarget then
      lines[#lines + 1] = "  - entity_id: " .. quote(entityId)
      if stateAttr then lines[#lines + 1] = "    state_attr: " .. quote(stateAttr) end
      if stateTemplate then lines[#lines + 1] = "    state_template: " .. quote(stateTemplate) end
      if remote then lines[#lines + 1] = "    remote: " .. quote(remote) end
      if favoritePositions then lines[#lines + 1] = "    favorite_positions: [" .. table.concat(favoritePositions, ", ") .. "]" end
      if panelControls then
        lines[#lines + 1] = "    panel_controls:"
        for _, control in ipairs(panelControls) do
          lines[#lines + 1] = "      - service: " .. quote(control.service)
          if control.glyph then lines[#lines + 1] = "        glyph: " .. quote(control.glyph) end
          if control.tooltip then lines[#lines + 1] = "        tooltip: " .. quote(control.tooltip) end
          if control.data then lines[#lines + 1] = "        data: " .. quote(noctalia.json.encode(control.data)) end
        end
      end
      if barTarget then lines[#lines + 1] = "    bar_target: true" end
      if hasBarActions then
        lines[#lines + 1] = "    bar_actions:"
        for _, actionName in ipairs({ "left_click", "right_click", "middle_click", "scroll_up", "scroll_down" }) do
          if barActions[actionName] then lines[#lines + 1] = "      " .. actionName .. ": " .. quote(barActions[actionName]) end
        end
      end
    end
    if condition and condition.entity and condition.state ~= nil then
      lines[#lines + 1] = "    conditions:"
      lines[#lines + 1] = "      entity: " .. quote(condition.entity)
      lines[#lines + 1] = "      state: " .. quote(condition.state)
      if condition["not"] == true then lines[#lines + 1] = "      not: true" end
      if condition["for"] ~= nil then lines[#lines + 1] = "      for: " .. quote(condition["for"]) end
    elseif not stateAttr and not stateTemplate and not remote and not favoritePositions and not panelControls and not barTarget and not hasBarActions then
      lines[#lines + 1] = "  - " .. quote(entityId)
    end
  end

  lines[#lines + 1] = "sections:"
  for _, section in ipairs(layout.sections or {}) do
    lines[#lines + 1] = "  - name: " .. quote(section.name)
    lines[#lines + 1] = "    collapsed: " .. (section.collapsed == true and "true" or "false")
    if section.when and section.when.entity and section.when.state ~= nil then
      lines[#lines + 1] = "    conditions:"
      lines[#lines + 1] = "      entity: " .. quote(section.when.entity)
      lines[#lines + 1] = "      state: " .. quote(section.when.state)
      if section.when["not"] == true then lines[#lines + 1] = "      not: true" end
      if section.when["for"] ~= nil then lines[#lines + 1] = "      for: " .. quote(section.when["for"]) end
    end
    lines[#lines + 1] = "    entities:"
    for _, entityId in ipairs(section.entities or {}) do
      local remote = layout.entity_remotes and layout.entity_remotes[entityId]
      local favoritePositions = layout.favorite_positions and layout.favorite_positions[entityId]
      local panelControls = layout.panel_controls and layout.panel_controls[entityId]
      local barTarget = layout.bar_target == entityId
      local barActions = barTarget and (layout.bar_actions or {}) or {}
      local hasBarActions = next(barActions) ~= nil
      if remote or favoritePositions or panelControls or barTarget or hasBarActions then
        lines[#lines + 1] = "      - entity_id: " .. quote(entityId)
        if remote then lines[#lines + 1] = "        remote: " .. quote(remote) end
        if favoritePositions then lines[#lines + 1] = "        favorite_positions: [" .. table.concat(favoritePositions, ", ") .. "]" end
        if panelControls then
          lines[#lines + 1] = "        panel_controls:"
          for _, control in ipairs(panelControls) do
            lines[#lines + 1] = "          - service: " .. quote(control.service)
            if control.glyph then lines[#lines + 1] = "            glyph: " .. quote(control.glyph) end
            if control.tooltip then lines[#lines + 1] = "            tooltip: " .. quote(control.tooltip) end
            if control.data then lines[#lines + 1] = "            data: " .. quote(noctalia.json.encode(control.data)) end
          end
        end
        if barTarget then lines[#lines + 1] = "        bar_target: true" end
        if hasBarActions then
          lines[#lines + 1] = "        bar_actions:"
          for _, actionName in ipairs({ "left_click", "right_click", "middle_click", "scroll_up", "scroll_down" }) do
            if barActions[actionName] then lines[#lines + 1] = "          " .. actionName .. ": " .. quote(barActions[actionName]) end
          end
        end
      else
        lines[#lines + 1] = "      - " .. quote(entityId)
      end
    end
  end

  if #(layout.bar_items or {}) > 0 then
    lines[#lines + 1] = "bar:"
    for _, item in ipairs(layout.bar_items) do
      lines[#lines + 1] = "  - entity_id: " .. quote(item.entity_id)
      lines[#lines + 1] = "    widget: " .. quote(item.widget or "text")
      if item.total_entity_id then lines[#lines + 1] = "    total_entity_id: " .. quote(item.total_entity_id) end
      if item.details then lines[#lines + 1] = "    details: " .. quote(item.details) end
      if item.total_unit then lines[#lines + 1] = "    total_unit: " .. quote(item.total_unit) end
      if item.state_format then lines[#lines + 1] = "    state_format: " .. quote(item.state_format) end
      if item.icon then lines[#lines + 1] = "    icon: " .. quote(item.icon) end
      if item.color then lines[#lines + 1] = "    color: " .. quote(item.color) end
      if item.position then lines[#lines + 1] = "    position: " .. quote(item.position) end
      local condition = item.conditions
      if condition and condition.entity and condition.state ~= nil then
        lines[#lines + 1] = "    conditions:"
        lines[#lines + 1] = "      entity: " .. quote(condition.entity)
        lines[#lines + 1] = "      state: " .. quote(condition.state)
        if condition["not"] == true then lines[#lines + 1] = "      not: true" end
        if condition["for"] ~= nil then lines[#lines + 1] = "      for: " .. quote(condition["for"]) end
      end
      local stateTemplate = (layout.state_templates or {})[item.entity_id]
      if stateTemplate then lines[#lines + 1] = "    state_template: " .. quote(stateTemplate) end
    end
  end

  if #(layout.automations or {}) > 0 then
    lines[#lines + 1] = "automations:"
    for _, automation in ipairs(layout.automations) do
      lines[#lines + 1] = "  - alias: " .. quote(automation.alias or "")
      lines[#lines + 1] = "    trigger:"
      for _, trigger in ipairs(automation.triggers or {}) do
        lines[#lines + 1] = "      - platform: " .. quote(trigger.platform or "state")
        if trigger.entity_id then lines[#lines + 1] = "        entity_id: " .. quote(trigger.entity_id) end
        if trigger.from ~= nil then lines[#lines + 1] = "        from: " .. quote(trigger.from) end
        if trigger.to ~= nil then lines[#lines + 1] = "        to: " .. quote(trigger.to) end
      end
      lines[#lines + 1] = "    action:"
      for _, action in ipairs(automation.actions or {}) do
        lines[#lines + 1] = "      - service: " .. quote(action.service or "")
        local data = action.data or {}
        if data.title ~= nil or data.message ~= nil then
          lines[#lines + 1] = "        data:"
          if data.title ~= nil then lines[#lines + 1] = "          title: " .. quote(data.title) end
          if data.message ~= nil then lines[#lines + 1] = "          message: " .. quote(data.message) end
        end
      end
    end
  end

  local domains = {}
  for domain in pairs(layout.domain_controls or {}) do domains[#domains + 1] = domain end
  table.sort(domains)
  if #domains > 0 then
    lines[#lines + 1] = "customization:"
    for _, domain in ipairs(domains) do
      lines[#lines + 1] = "  " .. domain .. ":"
      lines[#lines + 1] = "    panel_controls:"
      for _, control in ipairs(layout.domain_controls[domain] or {}) do
        lines[#lines + 1] = "      - service: " .. quote(control.service)
        if control.glyph then lines[#lines + 1] = "        glyph: " .. quote(control.glyph) end
        if control.tooltip then lines[#lines + 1] = "        tooltip: " .. quote(control.tooltip) end
        if control.data then lines[#lines + 1] = "        data: " .. quote(noctalia.json.encode(control.data)) end
      end
    end
  end

  local customizeKeys = {}
  for entityId in pairs(layout.labels or {}) do customizeKeys[entityId] = true end
  for entityId in pairs(layout.icons or {}) do customizeKeys[entityId] = true end
  local customizeIds = {}
  for entityId in pairs(customizeKeys) do customizeIds[#customizeIds + 1] = entityId end
  table.sort(customizeIds)
  if #customizeIds > 0 then
    lines[#lines + 1] = "homeassistant:"
    lines[#lines + 1] = "  customize:"
    for _, entityId in ipairs(customizeIds) do
      lines[#lines + 1] = "    " .. entityId .. ":"
      if layout.labels and layout.labels[entityId] then
        lines[#lines + 1] = "      friendly_name: " .. quote(layout.labels[entityId])
      end
      if layout.icons and layout.icons[entityId] then
        lines[#lines + 1] = "      icon: " .. quote(layout.icons[entityId])
      end
    end
  end
  return table.concat(lines, "\n") .. "\n"
end

return M
