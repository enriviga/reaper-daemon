local module = dofile("bridge/midi_pause.lua")
local M = module({ reaper = {}, find_track = function() end })
local checks = 0
local function eq(actual, expected, label)
  checks = checks + 1
  if actual ~= expected then
    error((label or "equality") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
  end
end
local function truth(value, label)
  eq(value, true, label)
end
local function raises(fn, match, label)
  checks = checks + 1
  local ok, err = pcall(fn)
  if ok or not tostring(err):find(match, 1, true) then
    error((label or "expected error") .. ": " .. tostring(err))
  end
end
local function note(start_ppq, end_ppq, extra)
  local result = { start_ppq = start_ppq, end_ppq = end_ppq, selected = false,
    muted = false, channel = 2, pitch = 64, velocity = 91, index = 0 }
  for key, value in pairs(extra or {}) do result[key] = value end
  return result
end

local gaps = {{start_time = 2, end_time = 4}}
local long = note(100, 500, { selected = true, muted = true })
local inside = note(250, 275)
local unchanged = note(600, 700)
local plan = M.plan_notes({long, inside, unchanged}, gaps, 0, 10, 1,
  function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end)
eq(plan.counts.removed, 1, "onsets inside the gap are removed")
eq(plan.counts.shortened, 1, "notes crossing into the gap are shortened")
eq(plan.counts.retriggered, 1, "long cross-gap notes retrigger after return")
eq(#plan.expected, 3, "plan contains head, retrigger and unaffected note")
eq(plan.expected[1].start_ppq, 100, "shortened head retains original onset")
eq(plan.expected[1].end_ppq, 200, "shortened head ends at gap onset")
eq(plan.expected[1].selected, true, "shortened head preserves selection")
eq(plan.expected[1].muted, true, "shortened head preserves mute")
eq(plan.expected[2].start_ppq, 400, "retrigger starts at gap end")
eq(plan.expected[2].end_ppq, 500, "retrigger restores original end")
eq(plan.expected[2].velocity, long.velocity, "retrigger preserves velocity")
eq(plan.expected[2].channel, long.channel, "retrigger preserves channel")
eq(plan.expected[2].muted, true, "retrigger preserves mute")
eq(plan.expected[2].selected, true, "retrigger preserves selection")

local near_limit = { used = 999999 }
raises(function()
  M.plan_notes({note(100, 500)}, gaps, 0, 10, 1,
    function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end,
    near_limit)
end, "PAUSE_LIMIT", "segment visits count against the aggregate planning budget")

local short = M.plan_notes({note(100, 250)}, gaps, 0, 10, 1.5,
  function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end)
eq(short.counts.retriggered, 0, "short residual duration is not retriggered")
eq(#short.expected, 1, "short note is only cut at pause start")
eq(short.expected[1].end_ppq, 200, "short note cutoff uses host PPQ boundary")

local multiple = M.plan_notes({note(100, 600)}, {
  {start_time = 2, end_time = 2.5}, {start_time = 4, end_time = 4.5},
}, 0, 10, 0, function(ppq) return ppq / 100 end,
  function(seconds) return seconds * 100 end)
eq(multiple.counts.retriggered, 2, "one held note can be retriggered across multiple gaps")
eq(#multiple.expected, 3, "multiple gaps produce three audible note segments")
eq(multiple.expected[1].end_ppq, 200, "first segment ends at first gap")
eq(multiple.expected[2].start_ppq, 250, "second segment starts at first return")
eq(multiple.expected[2].end_ppq, 400, "second segment ends at second gap")
eq(multiple.expected[3].start_ppq, 450, "third segment starts at second return")
local later_onset_gap = M.plan_notes({note(100, 600)}, {
  {start_time = 2, end_time = 2.5}, {start_time = 2.6, end_time = 4.5},
}, 0, 10, 0, function(ppq) return ppq / 100 end,
  function(seconds) return seconds * 100 end)
eq(later_onset_gap.counts.removed, 0, "later gaps do not discard an earlier surviving head")
eq(later_onset_gap.counts.retriggered, 2, "a second pause splits the already retriggered segment too")
eq(#later_onset_gap.expected, 3, "head and both audible post-gap segments survive")
eq(later_onset_gap.expected[1].end_ppq, 200, "head survives a later pause")
eq(later_onset_gap.expected[2].start_ppq, 250, "first return begins at first gap end")
eq(later_onset_gap.expected[2].end_ppq, 260, "intermediate segment ends at second pause")
eq(later_onset_gap.expected[3].start_ppq, 450, "second return begins at second gap end")

local onset_inside = M.plan_notes({note(250, 550)}, gaps, 0, 10, 0,
  function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end)
eq(onset_inside.counts.removed, 1, "note onset inside gap removes whole original note")
eq(onset_inside.counts.retriggered, 0, "note beginning in gap is never resurrected")
eq(#onset_inside.expected, 0, "no post-gap tail for note beginning in gap")

local function legacy_plan_notes(notes, windows, item_start, item_end, threshold)
  local expected, ops = {}, {}
  local counts = { removed = 0, shortened = 0, retriggered = 0 }
  local function seconds(ppq) return ppq / 100 end
  local function ppq(time) return time * 100 end
  for _, original in ipairs(notes) do
    local onset = seconds(original.start_ppq)
    local onset_in_gap = false
    for _, gap in ipairs(windows) do
      if onset >= gap.start_time - 1e-7 and onset < gap.end_time - 1e-7 then
        onset_in_gap = true; break
      end
    end
    if onset_in_gap then
      counts.removed = counts.removed + 1
      ops[#ops + 1] = { kind = "delete", index = original.index }
    else
      local segments = {{ start_ppq = original.start_ppq, end_ppq = original.end_ppq,
        selected = original.selected, muted = original.muted,
        channel = original.channel, pitch = original.pitch, velocity = original.velocity }}
      local cut, returns = false, 0
      for _, gap in ipairs(windows) do
        local next_segments = {}
        for _, segment in ipairs(segments) do
          local start_s, end_s = seconds(segment.start_ppq), seconds(segment.end_ppq)
          if start_s < gap.start_time - 1e-7 and end_s > gap.start_time + 1e-7 then
            local cutoff = ppq(gap.start_time)
            if cutoff > segment.start_ppq + 1e-4 then
              next_segments[#next_segments + 1] = {
                start_ppq = segment.start_ppq, end_ppq = cutoff,
                selected = segment.selected, muted = segment.muted,
                channel = segment.channel, pitch = segment.pitch, velocity = segment.velocity }
            end
            local residual = end_s - gap.end_time
            if segment.end_ppq > ppq(gap.end_time) + 1e-4
               and residual + 1e-7 >= threshold and residual > 1e-7
               and gap.end_time < item_end - 1e-7 then
              next_segments[#next_segments + 1] = {
                start_ppq = ppq(gap.end_time), end_ppq = segment.end_ppq,
                selected = segment.selected, muted = segment.muted,
                channel = segment.channel, pitch = segment.pitch, velocity = segment.velocity }
              returns = returns + 1
            end
            cut = true
          else
            next_segments[#next_segments + 1] = segment
          end
        end
        segments = next_segments
      end
      if not cut then
        expected[#expected + 1] = { start_ppq = original.start_ppq,
          end_ppq = original.end_ppq, selected = original.selected, muted = original.muted,
          channel = original.channel, pitch = original.pitch, velocity = original.velocity }
      elseif #segments == 0 then
        counts.removed = counts.removed + 1
        ops[#ops + 1] = { kind = "delete", index = original.index }
      else
        counts.shortened = counts.shortened + 1
        table.sort(segments, function(a, b) return a.start_ppq < b.start_ppq end)
        local head = segments[1]
        expected[#expected + 1] = head
        ops[#ops + 1] = { kind = "set_end", index = original.index, end_ppq = head.end_ppq }
        for i = 2, #segments do
          expected[#expected + 1] = segments[i]
          ops[#ops + 1] = { kind = "insert", note = segments[i] }
        end
      end
      counts.retriggered = counts.retriggered + returns
    end
  end
  table.sort(ops, function(a, b)
    if a.kind == "insert" or b.kind == "insert" then return b.kind == "insert" and a.kind ~= "insert" end
    if a.index ~= b.index then return a.index > b.index end
    return a.kind == "delete" and b.kind ~= "delete"
  end)
  return { expected = expected, ops = ops, counts = counts }
end

local function plan_signature(value)
  local function join(...)
    local values = {}
    for i = 1, select("#", ...) do values[i] = tostring(select(i, ...)) end
    return table.concat(values, ",")
  end
  local out = { join(value.counts.removed, value.counts.shortened,
    value.counts.retriggered) }
  for _, n in ipairs(value.expected) do
    out[#out + 1] = join("n", n.start_ppq, n.end_ppq, n.selected,
      n.muted, n.channel, n.pitch, n.velocity)
  end
  for _, op in ipairs(value.ops) do
    local n = op.note or {}
    out[#out + 1] = join("o", op.kind, op.index, op.end_ppq, n.start_ppq,
      n.end_ppq, n.selected, n.muted, n.channel, n.pitch, n.velocity)
  end
  return table.concat(out, "|")
end

local seed = 721913
local function random(limit)
  seed = (seed * 1103515245 + 12345) & 0x7fffffff
  return seed % limit
end
for trial = 1, 200 do
  local windows, cursor = {}, 0.2
  local window_count = 1 + random(5)
  for _ = 1, window_count do
    local first = cursor + random(5) / 10
    local last = first + 0.1 + random(10) / 10
    if last >= 9.8 then break end
    windows[#windows + 1] = { start_time = first, end_time = last }
    cursor = last + 0.1 + random(5) / 10
  end
  local notes = {}
  for index = 1, 1 + random(8) do
    local first = random(950)
    local last = first + 1 + random(1000 - first)
    notes[#notes + 1] = note(first, last, { index = index,
      selected = random(2) == 1, muted = random(2) == 1,
      channel = random(16), pitch = 36 + random(60), velocity = 1 + random(127) })
  end
  local threshold = random(40) / 10
  local current = M.plan_notes(notes, windows, 0, 10, threshold,
    function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end)
  local oracle = legacy_plan_notes(notes, windows, 0, 10, threshold)
  eq(plan_signature(current), plan_signature(oracle),
    "linear planner matches legacy output on randomized fixture " .. trial)
end

local item_clipped = M.plan_notes({note(500, 1000)},
  {{start_time = 7, end_time = 12}}, 0, 10, 0,
  function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end)
eq(item_clipped.counts.retriggered, 0, "item-clipped gap never invents an end-boundary retrigger")
eq(#item_clipped.expected, 1, "item-clipped pause keeps only the pre-gap head")
eq(item_clipped.expected[1].end_ppq, 700, "clipped gap cuts at its actual in-item start")
raises(function()
  M.plan_notes({note(-1, 100)}, gaps, 0, 10, 0,
    function(ppq) return ppq / 100 end, function(seconds) return seconds * 100 end)
end, "NOTE_OUTSIDE_ITEM", "hidden note outside item bounds is refused")

local function event(delta, flags, message)
  return string.pack("<i4Bi4", delta, flags, #message) .. message
end
local ccbz = string.char(0xFF, 0x0F) .. "CCBZ " .. string.char(0) .. string.pack("<f", 0.5)
local raw = table.concat({
  event(0, 0, string.char(0x92, 64, 91)),
  event(120, 16, string.char(0xB2, 7, 100)),
  event(0, 0, ccbz),
  event(120, 2, string.char(0xE2, 0, 70)),
  event(120, 0, string.char(0x82, 64, 0)),
})
local nonnotes = M.non_note_events(raw)
eq(#nonnotes, 3, "note on/off events are excluded from non-note signature")
eq(nonnotes[1].ppq, 120, "CC absolute PPQ is decoded from deltas")
eq(nonnotes[1].flags, 16, "CC curve flags are retained")
eq(nonnotes[2].ppq, 120, "CCBZ event remains attached at its absolute PPQ")
eq(nonnotes[2].message, ccbz, "CCBZ bytes are preserved exactly")
eq(nonnotes[3].ppq, 240, "pitch bend absolute PPQ is decoded")
eq(nonnotes[3].flags, 2, "pitch bend muted flag is preserved")
local release_velocity = M.nondefault_note_off_velocities(
  event(960, 0, string.char(0x82, 64, 37)))
eq(#release_velocity, 1, "non-default note-off velocity is detected in the raw buffer")
eq(release_velocity[1].velocity, 37, "raw note-off velocity is reported without normalization")
eq(release_velocity[1].channel, 2, "raw note-off channel is retained")
local item_end = 7680
local cc123 = string.char(0xB0, 123, 0)
local terminal_events = M.non_note_events(event(item_end, 0, cc123))
truth(terminal_events[1].final_record, "the final serialized record is marked for host-tail checks")
truth(M.same_non_notes({}, terminal_events, item_end),
  "REAPER's newly generated exact item-end All-Notes-Off is treated as host bookkeeping")
local intended_cc123 = {{ ppq = 120, flags = 0, message = cc123 }}
local with_generated_tail = {
  { ppq = 120, flags = 0, message = cc123 },
  { ppq = item_end, flags = 0, message = cc123, final_record = true },
}
local original_preserved, _, terminal_added = M.same_non_notes(intended_cc123, with_generated_tail, item_end)
truth(original_preserved,
  "an original CC123 is preserved while only the new terminal tail is excluded")
eq(terminal_added, true, "verification reports the REAPER-generated terminal event")
local multiple_terminal_originals = {
  { ppq = item_end, flags = 0, message = cc123 },
  { ppq = item_end, flags = 0, message = cc123 },
}
truth(M.same_non_notes(multiple_terminal_originals, {
  { ppq = item_end, flags = 0, message = cc123 },
  { ppq = item_end, flags = 0, message = cc123 },
  { ppq = item_end, flags = 0, message = cc123, final_record = true },
}, item_end), "multiple original terminal CC123 events retain their multiplicity")
truth(M.same_non_notes({{ ppq = item_end - 1, flags = 0, message = cc123 }}, {
  { ppq = item_end - 1, flags = 0, message = cc123 },
  { ppq = item_end, flags = 0, message = cc123, final_record = true },
}, item_end), "a legitimate near-end CC123 is preserved")
eq(M.same_non_notes({}, {{ ppq = 200, flags = 0, message = cc123, final_record = true }}, item_end),
  false, "a CC123 away from the exact item end is not ignored")
eq(M.same_non_notes({}, {{ ppq = item_end, flags = 2, message = cc123, final_record = true }}, item_end),
  false, "muted terminal CC123 is not mistaken for REAPER bookkeeping")
eq(M.same_non_notes({}, {{ ppq = item_end, flags = 0, message = string.char(0xB1, 123, 0), final_record = true }}, item_end),
  false, "a channel 1 terminal CC123 is not mistaken for REAPER bookkeeping")
local nonnotes_same, why = (function()
  return pcall(function()
    local expected = M.non_note_events(raw)
    local changed = event(120, 16, string.char(0xB2, 7, 100)) ..
      event(0, 0, ccbz) .. event(120, 2, string.char(0xE2, 0, 70))
    local ok, mismatch = M.non_note_events(changed), nil
    local same, reason = true, nil
    if #expected ~= #ok then same, reason = false, "count" end
    for i, entry in ipairs(expected) do
      if not ok[i] or entry.ppq ~= ok[i].ppq or entry.flags ~= ok[i].flags or entry.message ~= ok[i].message then
        same, reason = false, "different event"; break
      end
    end
    eq(same, true, "note edits leave CC/CCBZ/bend sequence unchanged")
    return mismatch or reason
  end)
end)()
eq(nonnotes_same, true, "non-note event sequence round-trip comparator")
raises(function() M.non_note_events("short") end, "MIDI_BUFFER_MALFORMED", "truncated event data is refused")
eq(M.pool_id_from_item_chunk("<ITEM\n<SOURCE MIDI\nPOOLEDEVTS {UNIQUE}\n>\n>\n"),
   "{UNIQUE}", "item pool GUID is parsed read-only")
local pool_ids = M.pool_ids_from_item_chunk("<ITEM\nPOOLEDEVTS {A}\n<TAKE\nPOOLEDEVTS {B}\n>\n>\n")
eq(#pool_ids, 2, "all take pool identifiers are discovered")
eq(pool_ids[2], "{B}", "per-take pool identifier is retained")

-- A compact fake host exercises all-before-write preflight, one-command writes,
-- and exact item-chunk rollback after native mutation failures.
local function make_host(fail_insert, source_kind, chunk, duplicate_pool, source_offset, raw_buffer,
                         too_many_items)
  local source = {}
  local take = {}
  local audio_source, audio_take, audio_item
  if too_many_items then
    audio_source, audio_take = {}, {}
    audio_take.source = audio_source
    audio_item = { take = audio_take, state_chunk = "<ITEM>\n" }
  end
  local state = {
    notes = { note(100, 500, { selected = true, muted = true }), note(250, 275), note(600, 700) },
    original = nil,
    raw = raw_buffer or raw,
    original_raw = raw_buffer or raw,
    insert_calls = 0,
  }
  local function copy_notes(rows)
    local out = {}
    for _, row in ipairs(rows) do
      local n = {}; for k, v in pairs(row) do n[k] = v end
      out[#out + 1] = n
    end
    return out
  end
  state.original = copy_notes(state.notes)
  local item = { state_chunk = chunk or "<ITEM\n<SOURCE MIDI\nPOOLEDEVTS {UNIQUE}\n>\n>\n",
    take = take }
  local track = { items = { item }, guid = "{TRACK}", name = "Pause MIDI" }
  local second_state, second_take, second_item, second_track, second_source
  if fail_insert == "mutate_second_then_fail" then
    second_take, second_source = {}, {}
    second_state = { notes = copy_notes(state.notes), raw = raw, original_raw = raw,
      insert_calls = 0 }
    second_state.original = copy_notes(second_state.notes)
    second_take.source = second_source
    second_item = { state_chunk = "<ITEM\n<SOURCE MIDI\nPOOLEDEVTS {SECOND}\n>\n>\n",
      take = second_take }
    second_track = { items = { second_item }, guid = "{TRACK2}", name = "Pause MIDI second" }
  end
  local other_source, other_take, other_track
  if duplicate_pool then
    other_source, other_take = {}, {}
    other_take.source = other_source
    other_track = { guid = "{OTHER}", name = "Pooled duplicate", items = {
      { take = other_take, state_chunk = "<ITEM\n<SOURCE MIDI\nPOOLEDEVTS {SHARED}\n>\n>\n" },
    } }
    item.state_chunk = "<ITEM\n<SOURCE MIDI\nPOOLEDEVTS {SHARED}\n>\n>\n"
  end
  local master = { items = {} }
  local api = {}
  function api.EnumProjects() return {}, "/tmp/pause.RPP" end
  function api.GetPlayState() return 0 end
  function api.GetMasterTrack() return master end
  function api.CountTracks() return 1 end
  function api.GetTrack(_, index)
    if index == 0 then return track end
    if index == 1 and second_track then return second_track end
    if index == 1 and other_track then return other_track end
    return nil
  end
  function api.GetTrackGUID(t) return t.guid end
  function api.GetTrackName(t) return true, t.name end
  function api.CountTrackMediaItems(t)
    return too_many_items and t == track and 8193 or #t.items
  end
  function api.GetTrackMediaItem(t, index)
    if too_many_items and t == track and index > 0 then return audio_item end
    return t.items[index + 1]
  end
  function api.CountTakes() return 1 end
  function api.GetMediaItemTake(value) return value.take or take end
  function api.GetActiveTake(value) return value.take or take end
  function api.GetMediaItemInfo_Value(value, key)
    local values = { D_POSITION = value == audio_item and 20 or 0,
      D_LENGTH = value == audio_item and 1 or 10, B_LOOPSRC = 0 }
    return values[key]
  end
  function api.GetMediaItemTakeInfo_Value(_, key)
    local values = { D_PLAYRATE = 1, B_REVERSE = 0, D_STARTOFFS = source_offset or 0 }
    return values[key]
  end
  function api.GetMediaItemTake_Source(value)
    if value == audio_take then return audio_source end
    return value.source or source
  end
  function api.GetMediaSourceType(value)
    if value == audio_source then return "WAVE" end
    return source_kind or "MIDI"
  end
  function api.GetItemStateChunk(value) return true, value.state_chunk end
  function api.SetItemStateChunk(value, chunk)
    if value == item and chunk == item.state_chunk then
      state.raw = state.original_raw
      state.notes = copy_notes(state.original)
    elseif value == second_item and chunk == second_item.state_chunk then
      second_state.raw = second_state.original_raw
      second_state.notes = copy_notes(second_state.original)
    else
      return false
    end
    return true
  end
  local function take_state(value) return value == second_take and second_state or state end
  function api.MIDI_GetAllEvts(value) return true, take_state(value).raw end
  function api.MIDI_CountEvts(value)
    local current = take_state(value)
    return true, #current.notes, 2, 0
  end
  function api.MIDI_GetNote(value, index)
    local current = take_state(value)
    local n = current.notes[index + 1]
    if not n then return false end
    return true, n.selected, n.muted, n.start_ppq, n.end_ppq,
      n.channel, n.pitch, n.velocity
  end
  function api.MIDI_GetProjTimeFromPPQPos(_, ppq) return ppq / 100 end
  function api.MIDI_GetPPQPosFromProjTime(_, seconds) return seconds * 100 end
  function api.MIDI_DisableSort() end
  function api.MIDI_DeleteNote(value, index)
    table.remove(take_state(value).notes, index + 1); return true
  end
  function api.MIDI_SetNote(value, index, _, _, _, new_end, _, _, _, _)
    take_state(value).notes[index + 1].end_ppq = new_end; return true
  end
  function api.MIDI_InsertNote(value, selected, muted, first, last, channel, pitch, velocity)
    local current = take_state(value)
    current.insert_calls = current.insert_calls + 1
    if fail_insert == true and current.insert_calls == 1 then return false end
    current.notes[#current.notes + 1] = { start_ppq = first, end_ppq = last,
      selected = selected, muted = muted, channel = channel, pitch = pitch,
      velocity = velocity }
    if fail_insert == "mutate_second_then_fail" and value == second_take then return false end
    return true
  end
  function api.MIDI_Sort(value)
    local current = take_state(value)
    table.sort(current.notes, function(a, b) return a.start_ppq < b.start_ppq end)
  end
  function api.UpdateArrange() end
  function api.CountTracks() return (other_track or second_track) and 2 or 1 end
  local pause = module({ reaper = api,
    find_track = function(args)
      if args.target_track_guid == "{TRACK2}" then return second_track, 2 end
      return track, 1
    end })
  return pause, state, track, item, source, take, second_state
end

local command, state = make_host(false)
local applied = command.command({ payload = { project_path = "/tmp/pause.RPP",
  track_guids = { "{TRACK}" }, gaps = gaps, retrigger_min_seconds = 1 } })
eq(applied.changed, true, "eligible pause command applies")
eq(applied.note_edits[1].removed, 1, "command removes one onset inside gap")
eq(applied.note_edits[1].shortened, 1, "command shortens one crossing note")
eq(applied.note_edits[1].retriggered, 1, "command adds a post-gap retrigger")
eq(#state.notes, 3, "command leaves exact expected note multiset")
eq(state.notes[1].end_ppq, 200, "command truncates crossing note")
eq(state.notes[2].start_ppq, 400, "command reattacks at return")

local rollback_command, rollback_state = make_host(true)
raises(function()
  rollback_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}" }, gaps = gaps, retrigger_min_seconds = 1 } })
end, "PAUSE_ROLLED_BACK", "partial native failure reports verified raw rollback")
eq(#rollback_state.notes, 3, "failed operation restores every original note")
eq(rollback_state.notes[1].start_ppq, 100, "rollback restores original onset")
eq(rollback_state.notes[1].end_ppq, 500, "rollback restores original note end")
eq(rollback_state.raw, rollback_state.original_raw, "rollback restores exact raw event bytes")

local offset_command, offset_state = make_host(false, nil, nil, false, 0.25)
raises(function()
  offset_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}" }, gaps = gaps, retrigger_min_seconds = 1 } })
end, "OFFSET_MIDI_UNSUPPORTED", "nonzero take source offset is refused before writes")
eq(#offset_state.notes, #offset_state.original, "offset refusal leaves notes untouched")

local nondefault_raw = table.concat({
  event(0, 0, string.char(0x92, 64, 91)),
  event(120, 16, string.char(0xB2, 7, 100)),
  event(120, 0, string.char(0x82, 64, 37)),
})
local release_command, release_state = make_host(false, nil, nil, false, 0, nondefault_raw)
raises(function()
  release_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}" }, gaps = gaps, retrigger_min_seconds = 1 } })
end, "NONDEFAULT_NOTE_OFF_VELOCITY_UNSUPPORTED",
  "take with expression-bearing note-off velocity is refused before writes")
eq(release_state.raw, release_state.original_raw,
  "release-velocity refusal preserves the exact event buffer")

local scan_command, scan_state = make_host(false, nil, nil, false, 0, nil, true)
raises(function()
  scan_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}" }, gaps = gaps, retrigger_min_seconds = 1 } })
end, "POOL_SCAN_LIMIT", "too many total project media items are refused before writes")
eq(#scan_state.notes, #scan_state.original, "bounded source scan refusal leaves MIDI untouched")

local multi_command, first_take_state, _, _, _, _, second_take_state =
  make_host("mutate_second_then_fail")
raises(function()
  multi_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}", "{TRACK2}" }, gaps = gaps, retrigger_min_seconds = 1 } })
end, "PAUSE_ROLLED_BACK", "failure after the first take restores every prepared item")
eq(first_take_state.raw, first_take_state.original_raw,
  "first completed take is restored byte-for-byte after second-take failure")
eq(second_take_state.raw, second_take_state.original_raw,
  "partially mutated failing take is restored byte-for-byte")
eq(#first_take_state.notes, #first_take_state.original,
  "first take note count is restored after later failure")
eq(#second_take_state.notes, #second_take_state.original,
  "failing take note count is restored after its mutation reports false")

-- Pool fan-out is exercised by the live fixture; parsing proves that an ID is
-- data, not a pool verdict by itself. A unique ID is allowed and repeated IDs
-- are rejected by the command's project-wide tally.
eq(M.pool_id_from_item_chunk("<ITEM\n<TAKE\nPOOLEDEVTS {SHARED}\n>\n>\n"),
   "{SHARED}", "pooled MIDI identity is parsed for cross-item matching")

local overlap_command, overlap_state = make_host(false)
raises(function()
  overlap_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}" }, gaps = {
      { start_time = 2, end_time = 3 }, { start_time = 3, end_time = 4 },
    }, retrigger_min_seconds = 0 } })
end, "OVERLAPPING_GAPS", "touching gaps must be combined explicitly")
eq(#overlap_state.notes, 3, "invalid gap input never mutates MIDI")

local pooled_command, pooled_state = make_host(false, "MIDI", nil, true)
raises(function()
  pooled_command.command({ payload = { project_path = "/tmp/pause.RPP",
    track_guids = { "{TRACK}" }, gaps = gaps, retrigger_min_seconds = 0 } })
end, "POOLED_MIDI_UNSUPPORTED", "a repeated POOLEDEVTS GUID is refused before mutation")
eq(#pooled_state.notes, 3, "pooled-source refusal leaves target note events untouched")

print(("test_midi_pause: OK (%d checks)"):format(checks))
