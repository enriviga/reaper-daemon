-- Bounded note-level pause planning and application. MIDI_GetAllEvts provides
-- byte-level snapshots and verification; affected item state chunks are the
-- exact rollback preimages because REAPER may normalize raw MIDI on set.
return function(api)
  local reaper = api.reaper
  local find_track = api.find_track
  local project_path = api.project_path
  local M = {}

  local MAX_TRACKS = 64
  local MAX_GAPS = 128
  local MAX_TAKES = 512
  local MAX_NOTES = 250000
  local MAX_PLAN_WORK = 1000000
  local MAX_RAW_BYTES = 64 * 1024 * 1024
  local MAX_POOL_SCAN_BYTES = 64 * 1024 * 1024
  local MAX_POOL_SCAN_ITEMS = 8192
  local EPS_TIME = 1e-7
  local EPS_PPQ = 1e-4

  local function finite(x)
    return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
  end

  local function number(value, label, minimum, maximum)
    local n = tonumber(value)
    if not finite(n) or n < minimum or n > maximum then
      error("BAD_PAUSE: " .. label .. " must be finite and in " .. minimum .. ".." .. maximum)
    end
    return n
  end

  local function normalized_gaps(input)
    if type(input) ~= "table" or #input == 0 or #input > MAX_GAPS then
      error("BAD_PAUSE: gaps must contain 1.." .. MAX_GAPS .. " windows")
    end
    local gaps = {}
    for i, item in ipairs(input) do
      if type(item) ~= "table" then error("BAD_PAUSE: gap " .. i .. " must be an object") end
      local first = number(item.start_time, "gap start_time", 0, 86400 * 366)
      local last = number(item.end_time, "gap end_time", 0, 86400 * 366)
      if last <= first then error("BAD_PAUSE: each gap needs end_time > start_time") end
      gaps[#gaps + 1] = { start_time = first, end_time = last }
    end
    table.sort(gaps, function(a, b)
      if a.start_time == b.start_time then return a.end_time < b.end_time end
      return a.start_time < b.start_time
    end)
    for i = 2, #gaps do
      if gaps[i].start_time <= gaps[i - 1].end_time + EPS_TIME then
        error("OVERLAPPING_GAPS: pause windows overlap or touch; combine them explicitly")
      end
    end
    return gaps
  end

  local function read_notes(take, remaining_budget)
    local ok, count, cc_count, text_count = reaper.MIDI_CountEvts(take)
    if not ok then error("MIDI_READ_FAILED: MIDI_CountEvts failed") end
    if not finite(count) or count < 0 or count > remaining_budget then
      error("PAUSE_LIMIT: affected MIDI notes exceed the bounded work limit")
    end
    local notes = {}
    for i = 0, count - 1 do
      local read_ok, selected, muted, first, last, channel, pitch, velocity =
        reaper.MIDI_GetNote(take, i)
      if not read_ok then error("MIDI_READ_FAILED: MIDI_GetNote failed at index " .. i) end
      notes[#notes + 1] = { index = i, start_ppq = first, end_ppq = last,
        selected = selected == true, muted = muted == true,
        channel = channel, pitch = pitch, velocity = velocity }
    end
    return notes, cc_count, text_count
  end

  local function note_key(note)
    return table.concat({ string.format("%.4f", note.start_ppq),
      string.format("%.4f", note.end_ppq), note.channel, note.pitch,
      note.velocity, note.muted and 1 or 0, note.selected and 1 or 0 }, ":")
  end

  local function note_multiset(notes)
    local result = {}
    for _, note in ipairs(notes) do
      local key = note_key(note)
      result[key] = (result[key] or 0) + 1
    end
    return result
  end

  -- Decode the official MIDI_GetAllEvts packed records for readback only.
  -- Return the exact ordered non-note event sequence in absolute PPQ, including
  -- selected/muted bits, CC-shape bits and CCBZ metadata bytes.
  function M.non_note_events(raw)
    if type(raw) ~= "string" then error("MIDI_READ_FAILED: MIDI_GetAllEvts did not return bytes") end
    local pos, absolute, events = 1, 0, {}
    while pos <= #raw do
      if #raw - pos + 1 < 9 then error("MIDI_BUFFER_MALFORMED: truncated event header") end
      local delta, flags, length, next_pos = string.unpack("<i4Bi4", raw, pos)
      if length < 0 or next_pos + length - 1 > #raw then
        error("MIDI_BUFFER_MALFORMED: invalid event message length")
      end
      absolute = absolute + delta
      local message = raw:sub(next_pos, next_pos + length - 1)
      local status = message:byte(1) or 0
      local class = status & 0xF0
      local is_note = #message >= 3 and (class == 0x80 or class == 0x90)
      if not is_note then
        events[#events + 1] = { ppq = absolute, flags = flags, message = message,
          final_record = next_pos + length - 1 == #raw }
      end
      pos = next_pos + length
    end
    return events
  end

  function M.nondefault_note_off_velocities(raw)
    if type(raw) ~= "string" then error("MIDI_READ_FAILED: MIDI_GetAllEvts did not return bytes") end
    local pos, absolute, result = 1, 0, {}
    while pos <= #raw do
      if #raw - pos + 1 < 9 then error("MIDI_BUFFER_MALFORMED: truncated event header") end
      local delta, _, length, next_pos = string.unpack("<i4Bi4", raw, pos)
      if length < 0 or next_pos + length - 1 > #raw then
        error("MIDI_BUFFER_MALFORMED: invalid event message length")
      end
      absolute = absolute + delta
      local message = raw:sub(next_pos, next_pos + length - 1)
      local status = message:byte(1) or 0
      if #message >= 3 and (status & 0xF0) == 0x80 and message:byte(3) ~= 0 then
        result[#result + 1] = { ppq = absolute, channel = status & 0x0F,
          pitch = message:byte(2), velocity = message:byte(3) }
      end
      pos = next_pos + length
    end
    return result
  end

  -- MIDI_GetAllEvts serializes REAPER's generated end-of-take All-Notes-Off
  -- as a final 12-byte record after a MIDI edit. Treat one extra exact terminal
  -- record as host bookkeeping, but preserve any matching event already in the
  -- preimage and every CC123 elsewhere in the take.
  function M.same_non_notes(before, after, item_end_ppq)
    local after_events = {}
    for i, event in ipairs(after) do after_events[i] = event end
    local terminal = after_events[#after_events]
    local generated_terminal = false
    if terminal and terminal.final_record and terminal.ppq == item_end_ppq
       and terminal.flags == 0 and terminal.message == string.char(0xB0, 123, 0) then
      local before_count, after_count = 0, 0
      for _, event in ipairs(before) do
        if event.ppq == item_end_ppq and event.flags == 0
           and event.message == terminal.message then before_count = before_count + 1 end
      end
      for _, event in ipairs(after_events) do
        if event.ppq == item_end_ppq and event.flags == 0
           and event.message == terminal.message then after_count = after_count + 1 end
      end
      if after_count > before_count then
        table.remove(after_events)
        generated_terminal = true
      end
    end
    after = after_events
    if #before ~= #after then
      local summary = {}
      for i = #before + 1, #after do
        local event, bytes = after[i], {}
        for j = 1, #event.message do bytes[#bytes + 1] = string.format("%02x", event.message:byte(j)) end
        summary[#summary + 1] = tostring(event.ppq) .. ":" .. table.concat(bytes)
      end
      return false, "non-note event count changed (" .. #before .. " -> " .. #after .. "); trailing=" .. table.concat(summary, ","), generated_terminal
    end
    for i, a in ipairs(before) do
      local b = after[i]
      if a.ppq ~= b.ppq or a.flags ~= b.flags or a.message ~= b.message then
        return false, "non-note event changed at ordered event " .. i, generated_terminal
      end
    end
    return true, nil, generated_terminal
  end

  local function hash_bytes(raw)
    local hash = 0x811c9dc5
    for i = 1, #raw do hash = ((hash ~ raw:byte(i)) * 16777619) & 0xffffffff end
    return "fnv1a32:" .. string.format("%08x", hash)
  end

  local function ppq_time(take, ppq)
    local t = reaper.MIDI_GetProjTimeFromPPQPos(take, ppq)
    if not finite(t) then error("MIDI_TIME_UNAVAILABLE: cannot map note position to project time") end
    return t
  end

  -- Pure transformation. Completed pre-gap segments stay finalized; only the
  -- one active tail can cross a later gap, so work grows linearly with gaps.
  function M.plan_notes(notes, gaps, item_start, item_end, retrigger_min_seconds,
                        time_from_ppq, ppq_from_time, work_budget)
    work_budget = work_budget or { used = 0 }
    local function charge(amount)
      work_budget.used = work_budget.used + amount
      if work_budget.used > MAX_PLAN_WORK then
        error("PAUSE_LIMIT: note and gap planning work exceeds the bounded limit")
      end
    end
    local expected, ops = {}, {}
    local counts = { removed = 0, shortened = 0, retriggered = 0 }
    for _, original in ipairs(notes) do
      charge(#gaps)
      local original_end_s = time_from_ppq(original.end_ppq)
      local original_start_s = time_from_ppq(original.start_ppq)
      if original_start_s < item_start - EPS_TIME or original_end_s > item_end + EPS_TIME then
        error("NOTE_OUTSIDE_ITEM: affected MIDI take contains a note outside its item's audible bounds")
      end
      local onset_in_gap = false
      for _, gap in ipairs(gaps) do
        if original_start_s >= gap.start_time - EPS_TIME
           and original_start_s < gap.end_time - EPS_TIME then
          onset_in_gap = true; break
        end
      end
      if onset_in_gap then
        counts.removed = counts.removed + 1
        ops[#ops + 1] = { kind = "delete", index = original.index }
      else
        local completed = {}
        local tail = { start_ppq = original.start_ppq, end_ppq = original.end_ppq,
          selected = original.selected, muted = original.muted,
          channel = original.channel, pitch = original.pitch, velocity = original.velocity }
        local cut_any, made_retrigger = false, 0
        for _, gap in ipairs(gaps) do
          charge(1)
          local start_s = time_from_ppq(tail.start_ppq)
          local end_s = time_from_ppq(tail.end_ppq)
          if start_s >= gap.end_time - EPS_TIME then
            -- The gap is before this active segment.
          elseif end_s <= gap.start_time + EPS_TIME then
            break
          elseif start_s < gap.start_time - EPS_TIME
             and end_s > gap.start_time + EPS_TIME then
            local gap_start = ppq_from_time(gap.start_time)
            local gap_end = ppq_from_time(gap.end_time)
            local cut_ppq = gap_start
            cut_any = true
            if cut_ppq > tail.start_ppq + EPS_PPQ then
              completed[#completed + 1] = {
                start_ppq = tail.start_ppq, end_ppq = cut_ppq,
                selected = tail.selected, muted = tail.muted,
                channel = tail.channel, pitch = tail.pitch,
                velocity = tail.velocity }
            end
            local residual = end_s - gap.end_time
            -- A return event must occur inside this item's audible interval;
            -- a gap continuing beyond item end must not create an at-end note.
            if tail.end_ppq > gap_end + EPS_PPQ
               and residual + EPS_TIME >= retrigger_min_seconds
               and residual > EPS_TIME and gap.end_time < item_end - EPS_TIME then
              tail = { start_ppq = gap_end, end_ppq = tail.end_ppq,
                selected = tail.selected, muted = tail.muted,
                channel = tail.channel, pitch = tail.pitch,
                velocity = tail.velocity }
              made_retrigger = made_retrigger + 1
            else
              tail = nil
              break
            end
          elseif start_s < gap.end_time - EPS_TIME
             and end_s > gap.start_time + EPS_TIME then
            error("PAUSE_PLAN_INVALID: active note tail starts inside a later gap")
          end
        end
        if not cut_any then
          expected[#expected + 1] = { start_ppq = original.start_ppq,
            end_ppq = original.end_ppq, selected = original.selected,
            muted = original.muted, channel = original.channel,
            pitch = original.pitch, velocity = original.velocity }
        else
          counts.shortened = counts.shortened + 1
          if #completed == 0 then
            error("PAUSE_PLAN_INVALID: truncated note lost its original onset")
          end
          if tail then completed[#completed + 1] = tail end
          local head = completed[1]
          if math.abs(head.start_ppq - original.start_ppq) > EPS_PPQ then
            error("PAUSE_PLAN_INVALID: truncated note lost its original onset")
          end
          expected[#expected + 1] = head
          ops[#ops + 1] = { kind = "set_end", index = original.index, end_ppq = head.end_ppq }
          for i = 2, #completed do
            expected[#expected + 1] = completed[i]
            ops[#ops + 1] = { kind = "insert", note = completed[i] }
          end
        end
        counts.retriggered = counts.retriggered + made_retrigger
      end
    end
    table.sort(ops, function(a, b)
      if a.kind == "insert" or b.kind == "insert" then return b.kind == "insert" and a.kind ~= "insert" end
      if a.index ~= b.index then return a.index > b.index end
      return a.kind == "delete" and b.kind ~= "delete"
    end)
    return { expected = expected, ops = ops, counts = counts }
  end

  local function sorted_gap_intersections(gaps, item_start, item_end, take)
    local intersections = {}
    for _, gap in ipairs(gaps) do
      if gap.start_time < item_end - EPS_TIME and gap.end_time > item_start + EPS_TIME then
        local first = math.max(gap.start_time, item_start)
        local last = math.min(gap.end_time, item_end)
        local first_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, first)
        local last_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, last)
        if not finite(first_ppq) or not finite(last_ppq) or last_ppq <= first_ppq then
          error("MIDI_TIME_UNAVAILABLE: gap cannot be mapped through this MIDI take")
        end
        intersections[#intersections + 1] = {
          start_time = gap.start_time, end_time = gap.end_time,
          clipped_start_time = first, clipped_end_time = last,
          start_ppq = first_ppq, end_ppq = last_ppq,
        }
      end
    end
    return intersections
  end

  local function get_source_type(source)
    return source and reaper.GetMediaSourceType(source, "") or nil
  end

  function M.pool_id_from_item_chunk(chunk)
    if type(chunk) ~= "string" then return nil end
    return chunk:match("[\r\n]%s*POOLEDEVTS%s+(%b{})")
  end

  function M.pool_ids_from_item_chunk(chunk)
    if type(chunk) ~= "string" then return nil end
    local ids = {}
    for id in chunk:gmatch("[\r\n]%s*POOLEDEVTS%s+(%b{})") do ids[#ids + 1] = id end
    return ids
  end

  local function source_aliases_in_project(wanted_sources)
    local seen, pool_counts = {}, {}
    local scan_bytes, scan_items, scan_takes = 0, 0, 0
    local function inspect_track(track)
      for i = 0, reaper.CountTrackMediaItems(track) - 1 do
        local item = reaper.GetTrackMediaItem(track, i)
        scan_items = scan_items + 1
        if scan_items > MAX_POOL_SCAN_ITEMS then
          error("POOL_SCAN_LIMIT: project has too many media items to prove source identity")
        end
        local item_takes = reaper.CountTakes(item)
        local item_chunk, pool_ids, pool_counted
        for take_index = 0, item_takes - 1 do
          scan_takes = scan_takes + 1
          if scan_takes > MAX_POOL_SCAN_ITEMS then
            error("POOL_SCAN_LIMIT: project has too many takes to prove source identity")
          end
          local take = reaper.GetMediaItemTake(item, take_index)
          if take then
          local source = reaper.GetMediaItemTake_Source(take)
          if source and wanted_sources[source] then
            seen[source] = (seen[source] or 0) + 1
          end
          local kind = get_source_type(source)
          if kind == "MIDI" or kind == "MIDIPOOL" then
            if not item_chunk then
              local ok, chunk = reaper.GetItemStateChunk(item, "", false)
              if not ok or type(chunk) ~= "string" then
                error("POOL_ID_UNVERIFIABLE: cannot inspect MIDI item source identity")
              end
              item_chunk = chunk
              pool_ids = M.pool_ids_from_item_chunk(chunk)
              if not pool_ids then
                error("POOL_ID_UNVERIFIABLE: cannot parse MIDI item source identity")
              end
              scan_bytes = scan_bytes + #chunk
              if scan_bytes > MAX_POOL_SCAN_BYTES then
                error("POOL_SCAN_LIMIT: MIDI item chunks exceed 64 MiB while checking pool identity")
              end
            end
            if not pool_counted then
              for _, pool_id in ipairs(pool_ids) do
                pool_counts[pool_id] = (pool_counts[pool_id] or 0) + 1
              end
              pool_counted = true
            end
          end
        end
        end
      end
    end
    inspect_track(reaper.GetMasterTrack(0))
    for i = 0, reaper.CountTracks(0) - 1 do inspect_track(reaper.GetTrack(0, i)) end
    for source, count in pairs(seen) do
      if count > 1 then
        return "source_pointer", count
      end
    end
    return nil, nil, pool_counts
  end

  local function snapshot_take(track_guid, track_name, track_index, item, item_index,
                              take, gaps, retrigger_min_seconds, totals)
    if totals.takes >= MAX_TAKES then
      error("PAUSE_LIMIT: affected MIDI takes exceed the bounded work limit")
    end
    local item_start = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local item_end = item_start + item_length
    local item_end_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, item_end)
    if not finite(item_end_ppq) then
      error("MIDI_TIME_UNAVAILABLE: item end cannot be mapped through this MIDI take")
    end
    local intersections = sorted_gap_intersections(gaps, item_start, item_end, take)
    if #intersections == 0 then return nil end
    if reaper.CountTakes(item) ~= 1 then
      error("MULTI_TAKE_UNSUPPORTED: affected item must have exactly one take")
    end
    if reaper.GetMediaItemInfo_Value(item, "B_LOOPSRC") == 1 then
      error("LOOPED_MIDI_UNSUPPORTED: affected MIDI item has loop source enabled")
    end
    local source_offset = reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS") or 0
    if math.abs(source_offset) > EPS_TIME then
      error("OFFSET_MIDI_UNSUPPORTED: affected MIDI item has nonzero source offset")
    end
    local playrate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
    if not finite(playrate) or math.abs(playrate - 1) > 1e-9 then
      error("PLAYRATE_MIDI_UNSUPPORTED: affected MIDI take must have normal play rate")
    end
    local reverse = reaper.GetMediaItemTakeInfo_Value(take, "B_REVERSE")
    if reverse == 1 then error("REVERSED_MIDI_UNSUPPORTED: affected take is reversed") end
    local source = reaper.GetMediaItemTake_Source(take)
    local source_type = get_source_type(source)
    if source_type == "MIDIPOOL" then
      error("POOLED_MIDI_UNSUPPORTED: affected take uses a pooled MIDI source")
    end
    if source_type ~= "MIDI" then
      error("NON_MIDI_ITEM: affected item source type is " .. tostring(source_type))
    end
    local chunk_ok, item_chunk = reaper.GetItemStateChunk(item, "", false)
    if not chunk_ok or type(item_chunk) ~= "string" then
      error("POOL_ID_UNVERIFIABLE: cannot inspect affected MIDI item source identity")
    end
    totals.snapshot_bytes = totals.snapshot_bytes + #item_chunk
    if totals.snapshot_bytes > MAX_RAW_BYTES then
      error("PAUSE_LIMIT: MIDI and item snapshots exceed 64 MiB")
    end
    local pool_ids = M.pool_ids_from_item_chunk(item_chunk)
    if not pool_ids then error("POOL_ID_UNVERIFIABLE: cannot parse affected MIDI item source identity") end
    local pool_id = pool_ids[1]
    local raw_ok, raw = reaper.MIDI_GetAllEvts(take)
    if not raw_ok or type(raw) ~= "string" then error("MIDI_READ_FAILED: MIDI_GetAllEvts failed") end
    totals.snapshot_bytes = totals.snapshot_bytes + #raw
    if totals.snapshot_bytes > MAX_RAW_BYTES then
      error("PAUSE_LIMIT: MIDI and item snapshots exceed 64 MiB")
    end
    local release_velocities = M.nondefault_note_off_velocities(raw)
    if #release_velocities > 0 then
      local first = release_velocities[1]
      error("NONDEFAULT_NOTE_OFF_VELOCITY_UNSUPPORTED: affected take has note-off velocity " ..
        first.velocity .. " at PPQ " .. first.ppq .. " (channel " .. first.channel .. ", pitch " .. first.pitch .. ")")
    end
    local notes, cc_count, text_count = read_notes(take, MAX_NOTES - totals.notes)
    totals.notes = totals.notes + #notes
    totals.takes = totals.takes + 1
    local nonnotes = M.non_note_events(raw)
    for _, note in ipairs(notes) do
      local first, last = ppq_time(take, note.start_ppq), ppq_time(take, note.end_ppq)
      if first < item_start - EPS_TIME or last > item_end + EPS_TIME then
        error("NOTE_OUTSIDE_ITEM: affected take contains hidden notes outside item bounds")
      end
    end
    local plan = M.plan_notes(notes, intersections, item_start, item_end,
      retrigger_min_seconds,
      function(ppq) return ppq_time(take, ppq) end,
      function(seconds) return reaper.MIDI_GetPPQPosFromProjTime(take, seconds) end,
      totals.plan_work)
    totals.planned_notes = totals.planned_notes + #plan.expected
    if totals.planned_notes > MAX_NOTES then
      error("PAUSE_LIMIT: planned MIDI notes exceed the bounded readback limit")
    end
    return {
      track_guid = track_guid, track_name = track_name, track_index = track_index,
      item = item, item_index = item_index, take = take, source = source,
      source_type = source_type, pool_id = pool_id,
      item_chunk = item_chunk,
      item_start = item_start, item_end = item_end,
      item_end_ppq = item_end_ppq,
      raw = raw, notes_before = notes, cc_count = cc_count,
      text_count = text_count, nonnotes_before = nonnotes,
      expected = plan.expected, ops = plan.ops, counts = plan.counts,
    }
  end

  local function validate_project_path(wanted)
    if type(wanted) ~= "string" or wanted == "" then
      error("BAD_PAUSE: project_path is required to guard the active project")
    end
    local _, actual = reaper.EnumProjects(-1, "")
    if actual ~= wanted then
      error("PROJECT_CHANGED: active project path does not match project_path; nothing changed")
    end
    return actual
  end

  local function validate_guids(value)
    if type(value) ~= "table" or #value == 0 or #value > MAX_TRACKS then
      error("BAD_PAUSE: track_guids must contain 1.." .. MAX_TRACKS .. " exact GUIDs")
    end
    local seen, result = {}, {}
    for i, guid in ipairs(value) do
      if type(guid) ~= "string" or guid == "" or seen[guid] then
        error("BAD_PAUSE: track_guids[" .. i .. "] must be a unique non-empty GUID")
      end
      seen[guid] = true
      result[#result + 1] = guid
    end
    return result
  end

  function M.command(command)
    local payload = command.payload or {}
    local active_path = validate_project_path(payload.project_path)
    if reaper.GetPlayState() ~= 0 then
      error("TRANSPORT_ACTIVE: stop transport before editing pause notes")
    end
    local track_guids = validate_guids(payload.track_guids)
    local gaps = normalized_gaps(payload.gaps)
    local threshold = number(payload.retrigger_min_seconds,
      "retrigger_min_seconds", 0, 86400)
    local totals = { notes = 0, planned_notes = 0, takes = 0, snapshot_bytes = 0,
      plan_work = { used = 0 } }
    local prepared, wanted_sources = {}, {}

    -- Resolve and validate the complete target set before taking a write path.
    for _, guid in ipairs(track_guids) do
      local track, track_index = find_track({ target_track_guid = guid })
      if not track or reaper.GetTrackGUID(track) ~= guid then
        error("TRACK_CHANGED: target GUID no longer resolves exactly: " .. guid)
      end
      if track == reaper.GetMasterTrack(0) then
        error("MASTER_UNSUPPORTED: pause note edits need ordinary MIDI tracks")
      end
      local _, track_name = reaper.GetTrackName(track, "")
      for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
        local item = reaper.GetTrackMediaItem(track, item_index)
        local item_start = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local item_end = item_start + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local affected = false
        for _, gap in ipairs(gaps) do
          if gap.start_time < item_end - EPS_TIME and gap.end_time > item_start + EPS_TIME then
            affected = true; break
          end
        end
        if affected then
          local take = reaper.GetActiveTake(item)
          if not take then error("NO_ACTIVE_TAKE: affected item has no active take") end
          local snap = snapshot_take(guid, track_name, track_index, item, item_index,
            take, gaps, threshold, totals)
          if snap then
            prepared[#prepared + 1] = snap
            wanted_sources[snap.source] = true
          end
        end
      end
    end
    if #prepared == 0 then error("NO_AFFECTED_MIDI: no eligible MIDI items overlap the requested gaps") end
    local alias, alias_count, pool_counts = source_aliases_in_project(wanted_sources)
    if alias then
      error("SHARED_MIDI_SOURCE_UNSUPPORTED: affected source is referenced by " .. alias_count .. " project items")
    end
    for _, snap in ipairs(prepared) do
      if snap.pool_id and (pool_counts[snap.pool_id] or 0) > 1 then
        error("POOLED_MIDI_UNSUPPORTED: POOLEDEVTS identity is shared by " ..
          tostring(pool_counts[snap.pool_id]) .. " project items")
      end
    end

    local changed = false
    for _, snap in ipairs(prepared) do
      if #snap.ops > 0 then changed = true end
    end
    if not changed then
      return { project_path = active_path, changed = false, gaps = gaps,
        note_edits = {}, message = "No MIDI note events intersected the requested pause windows." }
    end

    local mutated = false
    local ok, result = pcall(function()
      for _, snap in ipairs(prepared) do
        if #snap.ops > 0 then
          reaper.MIDI_DisableSort(snap.take)
          for _, op in ipairs(snap.ops) do
            -- A native API can mutate and still report failure; mark before
            -- each attempted edit so the catch path restores every snapshot.
            mutated = true
            local write_ok
            if op.kind == "delete" then
              write_ok = reaper.MIDI_DeleteNote(snap.take, op.index)
            elseif op.kind == "set_end" then
              write_ok = reaper.MIDI_SetNote(snap.take, op.index,
                nil, nil, nil, op.end_ppq, nil, nil, nil, true)
            else
              local note = op.note
              write_ok = reaper.MIDI_InsertNote(snap.take, note.selected, note.muted,
                note.start_ppq, note.end_ppq, note.channel, note.pitch, note.velocity, true)
            end
            if write_ok ~= true then
              error("MIDI_WRITE_FAILED: " .. op.kind .. " failed at note index " .. tostring(op.index))
            end
          end
        end
      end
      local verified_note_count = 0
      for _, snap in ipairs(prepared) do
        if #snap.ops > 0 then
          reaper.MIDI_Sort(snap.take)
          local after, cc_after, text_after = read_notes(snap.take,
            MAX_NOTES - verified_note_count)
          verified_note_count = verified_note_count + #after
          local wanted, actual = note_multiset(snap.expected), note_multiset(after)
          for key, count in pairs(wanted) do
            if actual[key] ~= count then
              error("MIDI_VERIFY_FAILED: expected note multiset differs on " .. snap.track_name)
            end
          end
          for key, count in pairs(actual) do
            if wanted[key] ~= count then
              error("MIDI_VERIFY_FAILED: unexpected note multiset differs on " .. snap.track_name)
            end
          end
          if cc_after ~= snap.cc_count or text_after ~= snap.text_count then
            error("MIDI_VERIFY_FAILED: CC/text event counts changed on " .. snap.track_name)
          end
          local raw_ok, raw_after = reaper.MIDI_GetAllEvts(snap.take)
          if not raw_ok then error("MIDI_VERIFY_FAILED: cannot reread MIDI event buffer") end
          local nonnotes_ok, why, generated_terminal = M.same_non_notes(snap.nonnotes_before,
            M.non_note_events(raw_after), snap.item_end_ppq)
          if not nonnotes_ok then
            error("MIDI_VERIFY_FAILED: " .. why .. " on " .. snap.track_name .. "; " .. tostring(snap.cleanup_report))
          end
          snap.generated_terminal = generated_terminal
          snap.raw_after = raw_after
        end
      end
      reaper.UpdateArrange()
      local summaries = {}
      for _, snap in ipairs(prepared) do
        if #snap.ops > 0 then
          summaries[#summaries + 1] = { track_guid = snap.track_guid,
            track = snap.track_name, item_index = snap.item_index,
            notes_before = #snap.notes_before, notes_after = #snap.expected,
            removed = snap.counts.removed, shortened = snap.counts.shortened,
            retriggered = snap.counts.retriggered,
            non_note_events_preserved = #snap.nonnotes_before,
            host_generated_terminal_cc123 = snap.generated_terminal and {
              ppq = snap.item_end_ppq, channel = 0, controller = 123, value = 0,
              final_record = true,
            } or nil,
            event_buffer_before_hash = hash_bytes(snap.raw),
            event_buffer_after_hash = hash_bytes(snap.raw_after),
            verified = true }
        end
      end
      return { project_path = active_path, changed = true, gaps = gaps,
        retrigger_min_seconds = threshold, note_edits = summaries,
        transaction = "one undo block; exact item-chunk rollback available" }
    end)
    if not ok then
      if mutated then
        local rollback_errors = {}
        for i = #prepared, 1, -1 do
          local snap = prepared[i]
          if #snap.ops > 0 then
            -- Restore the entire item chunk first. MIDI_SetAllEvts can append
            -- REAPER's generated end-of-take CC123 record when a loaded source
            -- has not yet been normalized; the chunk is the pre-write source
            -- representation and avoids treating that generated record as a
            -- user's event or silently accepting it as exact raw rollback.
            local restore_ok, restore_result = pcall(reaper.SetItemStateChunk,
              snap.item, snap.item_chunk, false)
            if not restore_ok or restore_result ~= true then
              rollback_errors[#rollback_errors + 1] = snap.track_name .. ": SetItemStateChunk failed"
            else
              local verify_ok, read_ok, readback = pcall(function()
                snap.take = reaper.GetActiveTake(snap.item)
                if not snap.take then return false, nil end
                return reaper.MIDI_GetAllEvts(snap.take)
              end)
              if not verify_ok then
                rollback_errors[#rollback_errors + 1] = snap.track_name .. ": could not reread restored take: " .. tostring(read_ok)
              elseif not read_ok or readback ~= snap.raw then
                local at = 1
                if type(readback) == "string" then
                  while at <= #snap.raw and snap.raw:byte(at) == readback:byte(at) do at = at + 1 end
                end
                rollback_errors[#rollback_errors + 1] = snap.track_name .. ": raw event rollback did not match (" ..
                  #snap.raw .. " -> " .. (type(readback) == "string" and #readback or "unavailable") ..
                  " bytes; first difference at " .. at .. ")"
              end
            end
          end
        end
        reaper.UpdateArrange()
        if #rollback_errors > 0 then
          error("PAUSE_ROLLBACK_FAILED: " .. tostring(result) .. "; " .. table.concat(rollback_errors, "; "))
        end
        error("PAUSE_ROLLED_BACK: " .. tostring(result) .. "; all affected raw MIDI buffers restored byte-for-byte")
      end
      error(result)
    end
    return result
  end

  return M
end
