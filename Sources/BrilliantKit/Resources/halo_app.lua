-- The program BrilliantKit runs on Halo. The phone decides everything; this
-- draws rows, streams the microphone, takes one photo when asked and reports
-- the button, and sleeps in standby when idle. Written against halo-firmware
-- 0.8.33. Frame uses its own program.
--
-- Phone to glasses: [type][size hi][size lo][payload], usually in one Bluetooth
-- write. A longer message goes on in [0x7F][type][more payload] writes.
-- Glasses to phone: [type][payload]. Types match BrilliantMessageType in Swift.
-- READY is [protocol][capabilities][firmware version].
--
-- Replies play through the speaker as one LC3 stream per conversation: the
-- phone writes LC3 frames to the audio characteristic and the firmware plays
-- them. This program only starts, stops and flushes that stream.

local PROTOCOL = 2

local MIC_DATA, MIC_END, MIC_LC3 = 0x05, 0x06, 0x11
local PHOTO_DATA, PHOTO_END = 0x07, 0x08
local BUTTON, READY, BATTERY, NOTICE = 0x09, 0x0a, 0x0c, 0x0e
local TAKE_PHOTO, SCREEN, BUTTON_SEEN, MIC = 0x0d, 0x21, 0x22, 0x30
local PAN = 0x23
local SPEAKER, SPEAKER_STATS = 0x31, 0x0f
local STANDBY, WAKE, STANDBY_ENTERED, KEEPALIVE = 0x32, 0x33, 0x10, 0xfe
local RESET_PARTIAL, CONT = 0x7e, 0x7f

local NOTICE_PHOTO_FAILED, NOTICE_MIC_LOST, NOTICE_STOPPED, NOTICE_SPEAKER_FAILED, NOTICE_LENS = 1, 2, 3, 4, 5
local QUALITY = { [0] = 'VERY_LOW', 'LOW', 'MEDIUM', 'HIGH', 'VERY_HIGH' }
local COLORS = { [0] = 0xFFFFFF, 0x4DD2FF, 0xFFB000, 0xFF5050, 0x9A9A9A }
local ROW_HEIGHT = 20
local LC3_FRAME = 40 -- bytes in one 10 ms LC3 frame at 16 kHz and 32 kbps

-- Standby. Tests shorten the times through globals; rawget keeps a strict _G happy.
local AAD_DB, AAD_QUIET_MS = 85, 1000 -- a sound this loud wakes the glasses, after this much quiet
local HEARTBEAT = rawget(_G, 'HALO_HEARTBEAT') or 15 -- seconds between keepalives in standby
local BATTERY_EVERY = rawget(_G, 'HALO_BATTERY_EVERY') or 120
local PHONE_GONE_STANDBY = rawget(_G, 'HALO_PHONE_GONE') or 10 -- seconds without a phone
local WAKE_MIC_LIMIT = rawget(_G, 'HALO_WAKE_MIC') or 5 -- a microphone started on waking stops itself
local ARM_SETTLE, DISARM_SETTLE, EARLY_AAD = 0.25, 0.35, 1.0
local WAKE_CODE = { timeout = 0, microphone = 1, button = 2 } -- anything else is 4; 'imu' is a heartbeat

local inbox, outbox = {}, {}
local partials = {} -- [type] = { size, data, give_up }: half a message, one per type
local rows = {}
local lens_on = false
local mic_on = false
local mic_running = nil -- the running microphone's rate, codec and echo flags
local mic_lc3, mic_seq, mic_carry = false, 0, ''
local speaker_on, speaker_cfg = false, nil
local photo = nil
local press_deadline, message_until = nil, nil
local connected = true
local ignore_presses_until, next_battery, next_charge_check, was_charging = nil, 0, 0, false
-- The idle policy (STANDBY with bit2 clear): standby after idle_after seconds with nothing going on.
local idle_after, sound_wake_wanted, listen_on_wake_wanted, last_activity = 0, false, false, 0
local mic_wanted = { rate = 16000, codec = 0, flags = 0 } -- the microphone a wake starts
local wake_mic_until = nil
local unlinked_since = nil

-- Halo raises a break once, in the innermost pcall. Hand it on so the phone
-- gets the command line back.
local function try(f, ...)
    local ok, result = pcall(f, ...)
    if not ok and type(result) == 'string' and result:find('interrupted$') then
        error(result, 0)
    end
    return ok, result
end

local function now() return frame.time.utc() end

-- Sends one packet, waiting out a busy radio for up to `patience` seconds.
local function send(data, patience)
    local give_up = now() + patience
    while true do
        if try(frame.bluetooth.send, data) then return true end
        if not frame.bluetooth.is_connected() or now() > give_up then return false end
        frame.sleep(0.002)
    end
end

-- Even, and small enough that each packet is one link-layer packet.
-- From brilliant_msg's audio.lua by CitizenOneX, BSD-3-Clause (THIRD_PARTY_NOTICES.md).
local function chunk_size()
    local size = math.min(frame.bluetooth.max_length() - 1, 240)
    return size - size % 2
end

local function notice(code, text)
    send(string.char(NOTICE, code) .. tostring(text):sub(1, 120), 1)
end

-- Lens ------------------------------------------------------------------

-- After standby the panel can take a moment to come back, so try for 0.24 s.
local function wake_lens()
    if lens_on then return true end
    for _ = 1, 8 do
        if try(frame.display.power_save, false) then
            lens_on = true
            return true
        end
        frame.sleep(0.03)
    end
    notice(NOTICE_LENS, 'lens did not wake')
    return false
end

local function blank_lens()
    frame.display.clear(0)
    rows = {}
    if lens_on then
        frame.display.power_save(true)
        lens_on = false
    end
end

-- Draws only the rows that changed. There is no second buffer to flip, so a
-- full clear on every word would flicker.
local function draw(new_rows)
    if next(new_rows) == nil then
        blank_lens()
        return
    end
    if not wake_lens() then
        rows = {} -- nothing is known to be on the lens: the next screen draws every row
        return
    end
    frame.display.set_font(1, 16, 1)
    for y in pairs(rows) do
        if not new_rows[y] then
            frame.display.rect(1, y, 256, ROW_HEIGHT, 0, true)
        end
    end
    for y, row in pairs(new_rows) do
        local old = rows[y]
        if not old or old.text ~= row.text or old.x ~= row.x or old.color ~= row.color then
            if old then frame.display.rect(1, y, 256, ROW_HEIGHT, 0, true) end
            frame.display.text(row.text, row.x, y, row.color)
        end
    end
    rows = new_rows
end

-- [x][y][color][length][text], repeated
local function parse_rows(payload)
    local parsed, at = {}, 1
    while at + 3 <= #payload do
        local x, y, color, length = payload:byte(at, at + 3)
        parsed[y + 1] = {
            x = x + 1,
            color = COLORS[color] or COLORS[0],
            text = payload:sub(at + 4, at + 3 + length),
        }
        at = at + 4 + length
    end
    return parsed
end

-- The glasses' own messages, for when the phone is not there to draw one.
local function local_message(first, second)
    draw({
        [109] = { x = 129 - #first * 8, color = COLORS[2], text = first },
        [133] = { x = 129 - #second * 8, color = COLORS[2], text = second },
    })
    message_until = now() + 4
end

-- While the speaker streams, the phone plays its own cues in the stream.
local function tone(seed)
    if speaker_on then return end
    if frame.sound then
        try(frame.sound.play_async, 'blip', { seed = seed, duration_ms = 150, volume = 25 })
    end
end

-- Microphone ------------------------------------------------------------

-- codec 0 is PCM, 1 is LC3 (16 kHz, 10 ms frames, 32 kbps: 40 bytes a frame).
-- flags: bit0 echo cancelling, bit1 voice filter, bit2 quiet (no start tone).
local function mic_config(rate, codec, flags)
    if codec == 1 then
        return { encoder = 'lc3', sample_rate = 16000, channels = 1, duration = 1000, bitrate = 32000,
                 gain = 3, aec = flags & 1 == 1, voice = flags & 2 == 2 }
    end
    return { sample_rate = rate, bit_depth = 16, channels = 1 }
end

-- Whole LC3 frames that fit in one packet after the type and sequence bytes.
local function lc3_packet_bytes()
    return math.max(LC3_FRAME, (math.min(frame.bluetooth.max_length() - 2, 240) // LC3_FRAME) * LC3_FRAME)
end

local function stop_mic()
    if mic_on then
        mic_on = false
        mic_running = nil
        try(frame.microphone.stop)
        -- Whatever was captured before the stop is dropped, not sent late.
        try(function()
            for _ = 1, 100 do
                if frame.microphone.read(200) == nil then return end
            end
        end)
        send(string.char(MIC_END), 0.5)
    end
end

-- `retry_window` is how long, in seconds, a busy microphone is tried again.
local function start_mic(rate, codec, flags, retry_window)
    codec = codec == 1 and 1 or 0
    if codec == 1 then rate = 16000 end
    local wanted = string.format('%d/%d/%d', rate, codec, flags & 3) -- the quiet bit is not config
    if mic_on then
        if mic_running == wanted then return end -- apps re-send "on" after every reply
        -- A second start{} tears the running capture down before it reads its
        -- table, so stop cleanly first and the phone sees MIC_END.
        stop_mic()
    end
    local give_up = now() + retry_window
    local ok, err
    while true do
        ok, err = try(frame.microphone.start, mic_config(rate, codec, flags))
        if ok or now() >= give_up then break end
        frame.sleep(0.01)
    end
    mic_on = ok
    if ok then
        mic_running = wanted
        mic_lc3, mic_seq, mic_carry = codec == 1, 0, ''
        if codec == 1 then
            -- start{} already set these; asked again in case a firmware ignores the fields
            if flags & 1 == 1 and frame.microphone.aec then try(frame.microphone.aec, true) end
            if flags & 2 == 2 and frame.microphone.voice then try(frame.microphone.voice, true) end
        end
        if flags & 4 == 0 then tone(7) end
    else
        mic_running = nil
        notice(NOTICE_MIC_LOST, err)
    end
end

local function pump_mic()
    for _ = 1, 10 do
        local ok, sound = try(frame.microphone.read, mic_lc3 and lc3_packet_bytes() or chunk_size())
        if not ok then
            mic_on = false
            mic_running = nil
            try(frame.microphone.stop)
            notice(NOTICE_MIC_LOST, sound)
            return
        end
        if sound == nil then
            stop_mic()
            return
        end
        if sound == '' then return end
        if mic_lc3 then
            -- Reads need not end on a frame boundary; the part frame waits for the next read.
            local data = mic_carry .. sound
            local whole = #data - #data % LC3_FRAME
            mic_carry = data:sub(whole + 1)
            if whole > 0 then
                send(string.char(MIC_LC3, mic_seq) .. data:sub(1, whole), 0.1)
                -- Counted even when the send is dropped, so the phone sees the gap.
                mic_seq = (mic_seq + 1) & 0xFF
            end
        else
            send(string.char(MIC_DATA) .. sound, 0.1)
        end
    end
end

-- Speaker ---------------------------------------------------------------

-- One LC3 stream (16 kHz, 10 ms frames, 32 kbps) for a whole conversation.
-- Between replies the firmware plays silence, which keeps the echo canceller's
-- reference going.
local function start_speaker(volume, gain, budget)
    if not frame.speaker then
        notice(NOTICE_SPEAKER_FAILED, 'no speaker')
        return
    end
    speaker_cfg = { encoder = 'lc3', sample_rate = 16000, channels = 1, duration = 1000,
                    bitrate = 32000, volume = volume, gain = gain, budget = budget }
    local ok, err
    for _ = 1, 10 do -- a tone holds the speaker for up to 150 ms
        ok, err = try(frame.speaker.start, speaker_cfg)
        if ok then break end
        frame.sleep(0.05)
    end
    speaker_on = ok
    if ok then
        if frame.speaker.stats then try(frame.speaker.stats, true) end
    else
        notice(NOTICE_SPEAKER_FAILED, err)
    end
end

local function stop_speaker()
    if speaker_on then
        speaker_on = false
        try(frame.speaker.stop)
    end
end

local send_speaker_stats -- defined below; a flush answers with it

-- For Hush and talking over a reply: stop() empties the firmware's 8 KB ring.
local function flush_speaker()
    if speaker_on then
        try(frame.speaker.stop)
        local ok, err = try(frame.speaker.start, speaker_cfg)
        if not ok then
            speaker_on = false
            notice(NOTICE_SPEAKER_FAILED, err)
        end
    end
    send_speaker_stats() -- the phone waits for this: sound sent after it is not flushed
end

-- Always answers, with zeros when the firmware has no stats.
function send_speaker_stats() -- assigns the local above
    local ok, s = false, nil
    if frame.speaker and frame.speaker.stats then ok, s = try(frame.speaker.stats) end
    if not ok or type(s) ~= 'table' then s = {} end
    send(string.char(SPEAKER_STATS) .. string.pack('>I4I4I4I4I4', s.ble_bytes or 0,
        s.ble_rejected_bytes or 0, s.frames_decoded or 0, s.frames_plc or 0, s.bytes_misaligned or 0), 0.5)
end

-- Camera ----------------------------------------------------------------

local function end_photo(err)
    photo = nil
    try(frame.camera.power_save, true)
    if err then notice(NOTICE_PHOTO_FAILED, err) end
end

local function start_photo(quality)
    if photo then return end
    photo = { quality = QUALITY[quality] or 'MEDIUM', stage = 'wake', sent = 0, give_up = now() + 10 }
    tone(21)
    local ok, err = try(frame.camera.power_save, false)
    if not ok then end_photo(err) end
end

-- Does a little of the photo and returns, so the microphone keeps running.
local function pump_photo()
    if now() > photo.give_up then
        end_photo('timed out')
        return
    end
    local ok, err = try(function()
        if photo.stage == 'wake' then
            if not frame.camera.is_awake or frame.camera.is_awake() then
                frame.camera.capture({ resolution = 640, quality = photo.quality })
                photo.stage = 'develop'
            end
        elseif photo.stage == 'develop' then
            if frame.camera.image_ready() then photo.stage = 'send' end
        else
            for _ = 1, 6 do
                local data = frame.camera.read(chunk_size())
                if data == nil then
                    if not send(string.char(PHOTO_END) .. string.pack('>I4', photo.sent), 2) then
                        error('link too slow')
                    end
                    photo.stage = 'done'
                    return
                elseif data ~= '' then
                    if not send(string.char(PHOTO_DATA) .. data, 2) then error('link too slow') end
                    photo.sent = photo.sent + #data
                end
            end
        end
    end)
    if not ok then
        end_photo(err)
    elseif photo.stage == 'done' then
        end_photo()
    end
end

-- Power -----------------------------------------------------------------

local function charging()
    if not frame.battery_charging then return false end
    local ok, c = try(frame.battery_charging)
    return ok and c == true
end

-- [level 0-100][charging 0/1]; level 0 means unknown.
local function send_battery()
    local ok, level = try(frame.battery_level)
    level = (ok and type(level) == 'number') and math.max(0, math.min(100, math.floor(level))) or 0
    was_charging = charging()
    send(string.char(BATTERY, level, was_charging and 1 or 0), 0.5)
end

local function disarm_aad()
    if frame.microphone.aad_callback then try(frame.microphone.aad_callback, nil) end
end

-- The callback does nothing: the sound wakes standby, and that is all it is for.
local function arm_aad()
    if frame.microphone.aad_callback then try(frame.microphone.aad_callback, function() end, AAD_DB, AAD_QUIET_MS) end
end

-- Sleeps until a press, a sound (when asked), the phone, or the charger, saying
-- so to the phone every HEARTBEAT seconds. Everything is off while it sleeps.
local function standby(sound_wake, listen_on_wake)
    if not frame.standby then return end
    disarm_aad() -- before the microphone stops: its teardown can set it off
    if mic_on then stop_mic() end -- always: the firmware leaks memory otherwise
    wake_mic_until = nil
    stop_speaker()
    if photo then end_photo() end
    blank_lens()
    message_until, press_deadline, partials = nil, nil, {}
    send(string.char(STANDBY_ENTERED, charging() and 1 or 0), 1)
    local last_battery = now()
    while true do
        local plugged = charging()
        disarm_aad()
        if sound_wake and not plugged then -- no sound wake on the charger
            frame.sleep(DISARM_SETTLE)
            arm_aad()
            frame.sleep(ARM_SETTLE)
        end
        -- Callbacks ran during the settle sleeps: a message or a press then wakes it
        -- as it would have from standby. A message is kept; taps do not wake.
        local pressed = false
        for _, code in ipairs(outbox) do pressed = pressed or code <= 3 end
        local src
        if #inbox > 0 then
            src = 'ble'
        elseif pressed then
            src = 'button'
        else
            outbox = {}
            local t0 = now()
            if not try(frame.standby, HEARTBEAT) then -- a break raises from here, through try
                -- It did not sleep, so wakeup_source() is stale and the loop would spin: stay awake,
                -- and tell the phone, which was told it sleeps, as if the phone had woken it.
                disarm_aad()
                if frame.bluetooth.is_connected() then send(string.char(KEEPALIVE, 4), 1) end
                last_activity = now()
                return
            end
            src = frame.wakeup_source and frame.wakeup_source() or 'unknown'
            if src == 'microphone' and now() - t0 < EARLY_AAD then
                src = nil -- the microphone settling, not a voice: sleep again
            end
        end
        if src == 'timeout' or src == 'imu' then
            if frame.bluetooth.is_connected() then
                send(string.char(KEEPALIVE, 0), 0.5)
                if now() - last_battery >= BATTERY_EVERY or plugged ~= was_charging then
                    send_battery()
                    last_battery = now()
                end
            end
        elseif src then
            disarm_aad()
            local code = WAKE_CODE[src] or 4
            outbox = {} -- presses queued while asleep, the waking one among them
            if code == 2 then ignore_presses_until = now() + 0.5 end
            send(string.char(KEEPALIVE, code), 1)
            if code == 2 and not frame.bluetooth.is_connected() then
                local_message('NO PHONE', 'CONNECTED') -- the press woke it, so it is not queued
            end
            if listen_on_wake and (code == 1 or code == 2) and frame.bluetooth.is_connected() then
                -- Never quiet: the tone tells the wearer the microphone is on.
                start_mic(mic_wanted.rate, mic_wanted.codec, mic_wanted.flags & 3, 0.25)
                if mic_on then wake_mic_until = now() + WAKE_MIC_LIMIT end
            end
            next_battery = 0 -- a fresh report after every wake
            last_activity = now() -- the idle policy counts from the wake
            return
        end
    end
end

-- Pan -------------------------------------------------------------------

-- Where the picture sits in the wearer's view. The firmware saves the pan to
-- flash on every set_pan and applies the saved value itself after standby,
-- so it is only written when it changes, and never at boot.
local function set_pan(x, y)
    if frame.display.get_pan then
        local same = false
        try(function()
            local px, py = frame.display.get_pan()
            same = px == x and py == y
        end)
        if same then return end
    end
    try(frame.display.set_pan, x, y)
end

-- Events ----------------------------------------------------------------

-- Callbacks run between any two instructions, so they only queue.
-- The press that woke the glasses is not also a press.
local function queue_button(code)
    return function()
        if ignore_presses_until and now() < ignore_presses_until then return end
        outbox[#outbox + 1] = code
    end
end

local function handle(kind, payload)
    if kind == SCREEN then
        message_until = nil
        draw(parse_rows(payload))
    elseif kind == MIC then
        wake_mic_until = nil -- the phone has taken over a microphone started on waking
        if payload:byte(1) == 1 then
            -- [on][rate/1000][codec][flags]; the two-byte form is PCM without echo cancelling
            start_mic(payload:byte(2) == 8 and 8000 or 16000, payload:byte(3) or 0, payload:byte(4) or 0, 0)
        else
            stop_mic()
        end
    elseif kind == TAKE_PHOTO then
        start_photo(payload:byte(1))
    elseif kind == BUTTON_SEEN then
        press_deadline = nil
    elseif kind == SPEAKER then
        -- [op][volume 0-100][gain 0-12][budget 0 or 10-100]; op 0 stop, 1 start, 2 flush, 3 stats
        local op = payload:byte(1)
        if op == 1 then
            local budget = payload:byte(4) or 50
            if budget ~= 0 then budget = math.max(10, math.min(100, budget)) end
            start_speaker(math.min(100, payload:byte(2) or 60), math.min(12, payload:byte(3) or 3), budget)
        elseif op == 0 then
            stop_speaker()
        elseif op == 2 then
            flush_speaker()
        elseif op == 3 then
            send_speaker_stats()
        end
    elseif kind == PAN and #payload >= 2 and frame.display.set_pan then
        -- [x+50][y+50], each kept to -50..50
        set_pan(math.max(-50, math.min(50, payload:byte(1) - 50)),
                math.max(-50, math.min(50, payload:byte(2) - 50)))
    elseif kind == STANDBY then
        -- [flags: bit0 sound wake, bit1 listen on wake, bit2 now][rate/1000][codec][mic flags][idle s]
        local flags = payload:byte(1) or 0
        mic_wanted = { rate = payload:byte(2) == 8 and 8000 or 16000, codec = payload:byte(3) or 0,
                       flags = payload:byte(4) or 0 }
        if flags & 4 == 4 then
            -- An asked-for standby leaves the idle policy's wake settings alone.
            standby(flags & 1 == 1, flags & 2 == 2)
        else
            idle_after = payload:byte(5) or 0
            sound_wake_wanted = flags & 1 == 1
            listen_on_wake_wanted = flags & 2 == 2
        end
    end
    -- WAKE needs nothing: any write wakes standby
end

-- One Bluetooth write. A first packet is [type][size hi][size lo][payload];
-- a continuation is [CONT][type][more payload], so it can never pass for a
-- first packet. Half messages are kept per type, so a message of another type
-- between two packets disturbs nothing.
local function receive(message)
    local kind = message:byte(1)
    if not kind then return end
    if kind == RESET_PARTIAL then -- [0x7E][0][1][type]
        local target = message:byte(4)
        if target then partials[target] = nil end
        return
    end
    if kind == CONT then
        local target = message:byte(2)
        local partial = target and partials[target]
        if not partial or now() > partial.give_up then
            if target then partials[target] = nil end
            return
        end
        partial.data = partial.data .. message:sub(3)
        if #partial.data == partial.size then
            partials[target] = nil
            handle(target, partial.data)
        elseif #partial.data > partial.size then
            partials[target] = nil -- longer than it said: dropped
        end
        return
    end
    if #message < 3 then return end
    local size = message:byte(2) << 8 | message:byte(3)
    local payload = message:sub(4)
    partials[kind] = nil -- a new first packet replaces a half message
    if #payload == size then
        handle(kind, payload)
    elseif #payload < size then
        partials[kind] = { size = size, data = payload, give_up = now() + 2 }
    end
    -- longer than its size: damaged, ignored
end

local function phone_gone()
    local was_busy = mic_on or photo ~= nil
    if mic_on then
        mic_on = false
        mic_running = nil
        try(frame.microphone.stop)
    end
    if photo then end_photo() end
    stop_speaker()
    inbox, outbox, partials, press_deadline = {}, {}, {}, nil
    if was_busy or next(rows) then local_message('PHONE LOST', 'WAITING') end
end

local function step()
    local linked = frame.bluetooth.is_connected()
    if connected and not linked then phone_gone() end
    connected = linked

    while #inbox > 0 do
        last_activity = now()
        receive(table.remove(inbox, 1))
    end

    if #outbox > 0 then last_activity = now() end
    while #outbox > 0 do
        local code = table.remove(outbox, 1)
        if linked and send(string.char(BUTTON, code), 1) then
            if code <= 3 then press_deadline = now() + 4 end
        else
            local_message('NO PHONE', 'CONNECTED')
        end
    end

    if press_deadline and now() > press_deadline then
        press_deadline = nil
        local_message('NO ANSWER', 'FROM PHONE')
    end
    if message_until and now() > message_until then
        message_until = nil
        blank_lens()
    end

    if wake_mic_until and now() > wake_mic_until then
        wake_mic_until = nil -- nobody asked for it in time
        stop_mic()
    end
    if mic_on then pump_mic() end
    if photo then pump_photo() end

    if mic_on or speaker_on or photo then last_activity = now() end
    if linked then
        unlinked_since = nil
        if idle_after > 0 and now() - last_activity > idle_after then
            standby(sound_wake_wanted, listen_on_wake_wanted)
        end
    else
        unlinked_since = unlinked_since or now()
        if now() - unlinked_since > PHONE_GONE_STANDBY and not mic_on and not photo then
            standby(false, false)
            unlinked_since = now()
        end
    end
end

-- What this firmware can do: bit0 speaker, bit1 echo cancelling, bit2 sound
-- wake, bit3 standby, bit4 display pan, bit5 charging report.
local function capabilities()
    local caps = 0
    if frame.speaker then caps = caps | 1 end
    if frame.microphone.aec then caps = caps | 2 end
    if frame.microphone.aad_callback then caps = caps | 4 end
    if frame.standby then caps = caps | 8 end
    if frame.display.set_pan then caps = caps | 16 end
    if frame.battery_charging then caps = caps | 32 end
    return caps
end

local function forget_callbacks()
    frame.bluetooth.receive_callback(nil)
    frame.button.single(nil)
    frame.button.double(nil)
    frame.button.long(nil)
    pcall(frame.imu.tap_callback, nil)
end

local function run()
    frame.bluetooth.receive_callback(function(data) inbox[#inbox + 1] = data end)
    frame.button.single(queue_button(1))
    frame.button.double(queue_button(2))
    frame.button.long(queue_button(3))
    local taps = { single = 4, double = 5, triple = 6 }
    try(frame.imu.tap_callback, function(kind) outbox[#outbox + 1] = taps[kind] or 4 end)

    try(frame.camera.power_save, true)
    -- The echo canceller's tuning is shared by every program; start from the defaults.
    if frame.microphone.aec_tune then try(frame.microphone.aec_tune, 'defaults') end
    -- The panel keeps its state across a program restart, so it may still be lit.
    try(frame.display.power_save, true)
    lens_on = false
    blank_lens()
    send(string.char(READY, PROTOCOL, capabilities()) .. tostring(frame.FIRMWARE_VERSION), 2)
    last_activity = now()

    while true do
        step()
        if connected and now() > next_charge_check then
            next_charge_check = now() + 2
            if charging() ~= was_charging then next_battery = 0 end -- plugged in or out: say so now
        end
        if connected and now() > next_battery then
            send_battery()
            next_battery = now() + BATTERY_EVERY
        end
        if mic_on or photo then
            frame.sleep(0.004)
        else
            frame.sleep(0.04)
        end
    end
end

-- However it ends, nothing is left listening, looking or lit.
local ok, err = pcall(run)
pcall(forget_callbacks)
pcall(disarm_aad)
pcall(frame.microphone.stop)
if frame.speaker then pcall(frame.speaker.stop) end
pcall(frame.camera.power_save, true)
pcall(blank_lens)
if not ok and not tostring(err):find('interrupted$') then
    pcall(notice, NOTICE_STOPPED, err)
end
