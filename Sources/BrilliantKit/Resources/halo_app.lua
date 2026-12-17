-- The program BrilliantKit runs on Halo. The phone decides everything; this
-- draws rows, streams the microphone, takes one photo when asked and reports
-- the button, and sleeps in standby when idle. Written against halo-firmware
-- 0.8.35. Frame uses its own program.
--
-- It speaks brilliant_sdk's protocol, on the SDK's own data.lua and camera.lua
-- (vendored unmodified, BSD-3-Clause, THIRD_PARTY_NOTICES.md). Phone to
-- glasses: data.lua's framing, every packet acknowledged. Glasses to phone:
-- [code][payload]. A code the SDK uses keeps the SDK's meaning; 0x80 to 0x9F are
-- the kit's own. The table: KitCommand and KitReport in Swift, docs/protocol.md.
-- READY is [protocol][capabilities][firmware version].
--
-- Replies play through the speaker as one LC3 stream per conversation: the
-- phone writes LC3 frames to the audio characteristic and the firmware plays
-- them. This program only starts, stops and flushes that stream.

local data = require('data.min')
local camera = require('camera.min')
local imu = require('imu.min')

local PROTOCOL = 6

-- Glasses to phone, SDK codes
local MIC_DATA, MIC_END = 0x05, 0x06         -- audio.lua
local TAP, CLICK, BATTERY = 0x09, 0x0b, 0x0c -- tap.lua, RxClick, battery.lua (plus a charging byte)
local IMU = 0x0a                             -- imu.lua
-- Glasses to phone, the kit's own
local READY, NOTICE, SPEAKER_STATS, STANDBY_ENTERED, KEEPALIVE = 0x90, 0x91, 0x92, 0x93, 0x94
local MIC_GAP, MIC_STARTED, DISPLAY_STATE, CAMERA_STATS = 0x95, 0x96, 0x97, 0x98
local ANCS, SYSTEM_INFO = 0x99, 0x9a
-- Phone to glasses: TxCaptureSettings (camera.lua), then the kit's own
local TAKE_PHOTO = 0x0d
-- Phone to glasses: the SDK examples' exposure codes, for firmware with frame.camera.auto (camera.lua)
local MANUAL_EXPOSURE, AUTO_EXPOSURE, AUTO_EXPOSURE_STEP, METERING = 0x0c, 0x0e, 0x0f, 0x12
local SCREEN, BUTTON_SEEN, PAN, MIC, SPEAKER, STANDBY, WAKE = 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86
local DRAW, SENSE, CAMERA_CONTROL = 0x87, 0x88, 0x89
local NOTIFICATIONS, SOUND, SYSTEM = 0x8a, 0x8b, 0x8c
local SOUND_EFFECT = 0x20 -- the SDK example's TxSoundEffect: [seed uint32][preset name]

local NOTICE_PHOTO_FAILED, NOTICE_MIC_LOST, NOTICE_STOPPED, NOTICE_SPEAKER_FAILED, NOTICE_LENS = 1, 2, 3, 4, 5
local NOTICE_DRAW, NOTICE_CAMERA, NOTICE_NOTIFICATIONS, NOTICE_SOUND, NOTICE_SYSTEM = 6, 7, 8, 9, 10
-- ANCS: event and attribute numbers on the wire, and what a text request asks the phone for
local ANCS_EVENTS = { added = 0, modified = 1, removed = 2 }
local ANCS_FIELDS = { 'app_identifier', 'title', 'subtitle', 'message', 'date',
                      'positive_action_label', 'negative_action_label' }
local ANCS_REQUEST = { app_identifier = true, title = 64, subtitle = 64, message = 256, date = true,
                       positive_action_label = true, negative_action_label = true }
-- CAMERA_CONTROL's control numbers, by their frame.camera.mpix.cid names
local CAMERA_CIDS = { [0] = 'BLACK_LEVEL', 'GAMMA_LEVEL', 'RED_BALANCE', 'BLUE_BALANCE', 'JPEG_QUALITY' }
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

local inbox, outbox = {}, {} -- inbox: {code, payload} from data.lua; outbox: {code, byte} to send
local reports = {} -- whole packets from callbacks, sent by step()
local notifications_on, speaker_paused = false, false
local clock_shift = 0 -- what setting the clock added to frame.time.utc(), so now() never jumps
local rows = {}
local lens_on = false
local drawn = false -- the app drew on the lens: the next rows start from a clear lens
local mic_on = false
local mic_running = nil -- the running microphone's rate, codec and echo flags
local mic_lc3, mic_lost, mic_carry = false, 0, ''
local speaker_on, speaker_cfg = false, nil
local photo = nil
local imu_every, next_imu = 0, 0 -- seconds between IMU readings while the phone wants them; 0 is off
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

local function now() return frame.time.utc() - clock_shift end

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
-- From the SDK's audio.lua by CitizenOneX, BSD-3-Clause (THIRD_PARTY_NOTICES.md).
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
    drawn = false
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
    if drawn then
        frame.display.clear(0)
        rows, drawn = {}, false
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

-- An indexed sprite (TxSprite bytes) at x, y; a compressed one goes through frame.compression.
local function sprite_at(x, y, offset, s)
    local w, h, compressed, bpp, n = string.unpack('>I2I2BBB', s)
    local opts = { palette_data = s:sub(8, 7 + n * 3) }
    local pixels = s:sub(8 + n * 3)
    if compressed > 0 then
        frame.compression.process_function(function(plain)
            frame.display.bitmap(x, y, w, 1 << bpp, offset, plain, opts)
        end)
        frame.compression.decompress(pixels, (w * h * bpp + 7) // 8)
    else
        frame.display.bitmap(x, y, w, 1 << bpp, offset, pixels, opts)
    end
end

-- The app's own drawing: [op][arguments], repeated. Numbers are big-endian,
-- colours 0xRRGGBB in 3 bytes, positions 1-based as in frame.display.
--  0 clear | 1 pixel x y c | 2 line x0 y0 x1 y1 c | 3 rect x y w h c filled
--  4 circle x y r c filled | 5 polygon n, n times x y, c | 6 text x y c font size scale len text
--  7 palette index r g b | 8 sprite x y offset len TxSprite | 9 brightness 0-100
--  10 report: DISPLAY_STATE [brightness]
local function paint(payload)
    local d, at, awake = frame.display, 1, nil
    local function lens()
        if awake == nil then
            awake = wake_lens()
            if awake then drawn = true end
        end
        return awake
    end
    local function take(format)
        local values = table.pack(string.unpack(format, payload, at))
        at = values[values.n]
        return table.unpack(values, 1, values.n - 1)
    end
    while at <= #payload do
        local op = payload:byte(at)
        at = at + 1
        if op == 0 then
            if lens() then d.clear(0) end
        elseif op == 1 then
            local x, y, c = take('>I2I2I3')
            if lens() then d.set_pixel(x, y, c) end
        elseif op == 2 then
            local x0, y0, x1, y1, c = take('>I2I2I2I2I3')
            if lens() then d.line(x0, y0, x1, y1, c) end
        elseif op == 3 then
            local x, y, w, h, c, filled = take('>I2I2I2I2I3B')
            if lens() then d.rect(x, y, w, h, c, filled == 1) end
        elseif op == 4 then
            local x, y, r, c, filled = take('>I2I2I2I3B')
            if lens() then d.circle(x, y, r, c, filled == 1) end
        elseif op == 5 then
            local points = {}
            for i = 1, 2 * take('B') do points[i] = take('>I2') end
            local c = take('>I3')
            if lens() then d.polygon(points, c) end
        elseif op == 6 then
            local x, y, c, font, size, scale, text = take('>I2I2I3BBBs2')
            if lens() then
                d.set_font(font, size, scale)
                d.text(text, x, y, c)
            end
        elseif op == 7 then
            local index, r, g, b = take('BBBB')
            d.assign_color(index, r, g, b)
        elseif op == 8 then
            local x, y, offset, s = take('>I2I2Bs2')
            if lens() then sprite_at(x, y, offset, s) end
        elseif op == 9 then
            local value = take('B')
            if d.brightness then d.brightness(math.min(100, value)) end
        elseif op == 10 then
            send(string.char(DISPLAY_STATE, d.brightness and d.brightness() or 0), 1)
        else
            error('unknown drawing ' .. op)
        end
    end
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

-- Whole LC3 frames that fit in one packet after the code byte.
local function lc3_packet_bytes()
    return math.max(LC3_FRAME, (math.min(frame.bluetooth.max_length() - 1, 240) // LC3_FRAME) * LC3_FRAME)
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
        mic_lc3, mic_lost, mic_carry = codec == 1, 0, ''
        -- Says how the sound that follows on MIC_DATA is coded.
        send(string.char(MIC_STARTED, codec, rate // 1000), 0.5)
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
                -- Frames that could not go out are counted, so the phone can fill the gap.
                if mic_lost > 0 and send(string.char(MIC_GAP, math.min(255, mic_lost)), 0.02) then mic_lost = 0 end
                if not send(string.char(MIC_DATA) .. data:sub(1, whole), 0.1) then
                    mic_lost = mic_lost + whole // LC3_FRAME
                end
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
local take_messages, forget_partials -- defined below; standby uses them

-- For Hush and talking over a reply: stop() empties the firmware's 8 KB ring.
local function flush_speaker()
    if speaker_on and not speaker_paused then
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

-- payload is TxCaptureSettings, read by the SDK's camera.lua.
local function start_photo(payload)
    if photo then return end
    local ok, settings = try(camera.parse_capture_settings, payload)
    if not ok or not settings.quality then
        notice(NOTICE_PHOTO_FAILED, 'bad capture settings')
        return
    end
    photo = { settings = settings, stage = 'wake', give_up = now() + 10 }
    tone(21)
    local woke, err = try(frame.camera.power_save, false)
    if not woke then end_photo(err) end
end

-- Does a little of the photo and returns, so the microphone keeps running.
-- camera.lua sends it: PHOTO_DATA (0x07) pieces, then an empty PHOTO_END (0x08).
local function pump_photo()
    if now() > photo.give_up then
        end_photo('timed out')
        return
    end
    local ok, err = try(function()
        if photo.stage == 'wake' then
            if not frame.camera.is_awake or frame.camera.is_awake() then
                camera.start_capture(photo.settings)
                photo.stage = 'send'
            end
        elseif not camera.send_pending(6) then
            photo.stage = 'done'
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
    message_until, press_deadline = nil, nil
    forget_partials()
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
        take_messages()
        local pressed = false
        for _, event in ipairs(outbox) do pressed = pressed or event[1] == CLICK end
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
local function queue_click(kind)
    return function()
        if ignore_presses_until and now() < ignore_presses_until then return end
        outbox[#outbox + 1] = { CLICK, kind }
    end
end

-- The tap kinds tap.lua sends.
local TAP_KINDS = { single = 1, double = 2, triple = 3 }

-- CAMERA_CONTROL: [1][control][value int32] sets one of Halo's picture controls;
-- [2] sends CAMERA_STATS, the last frame's RGB average, minimum and maximum.
local function camera_control(payload)
    local mpix = frame.camera.mpix
    local op = payload:byte(1)
    if op == 1 then
        local name = CAMERA_CIDS[payload:byte(2)]
        if not name then error('unknown camera control ' .. tostring(payload:byte(2))) end
        mpix.set_ctrl(mpix.cid[name], (string.unpack('>i4', payload, 3)))
    elseif op == 2 then
        local st = mpix.get_stats()
        send(string.pack('>Bi4i4i4i4i4i4i4i4i4', CAMERA_STATS,
            st.rgb_average_r, st.rgb_average_g, st.rgb_average_b,
            st.rgb_min_r, st.rgb_min_g, st.rgb_min_b,
            st.rgb_max_r, st.rgb_max_g, st.rgb_max_b), 1)
    else
        error('unknown camera op ' .. tostring(op))
    end
end

-- The SDK's exposure messages, run by camera.lua where the firmware has frame.camera.auto.
local function exposure(kind, payload)
    if not frame.camera.auto then error('this firmware has no exposure control') end
    if kind == MANUAL_EXPOSURE then
        camera.set_manual_exp_settings(camera.parse_manual_exp_settings(payload))
    elseif kind == AUTO_EXPOSURE then
        camera.set_auto_exp_settings(camera.parse_auto_exp_settings(payload))
    elseif kind == AUTO_EXPOSURE_STEP then
        camera.send_autoexp_result(camera.run_auto_exposure())
    else
        camera.send_metering_data()
    end
end

-- iPhone notifications (ANCS) ---------------------------------------------

-- ANCS reports, by their second byte:
--   [0][available 0/1]
--   [1][event][uid u32][category][count][flags][dropped]; flags: bit0 silent,
--      bit1 important, bit2 there before, bit3 positive action, bit4 negative action
--   [2][uid u32][field][piece of text], as many as needed, then [2][uid u32][255][error];
--      fields 1 app identifier, 2 title, 3 subtitle, 4 message, 5 date, 6 and 7 the action labels
--   [3][error s1][app identifier s1][display name s1]
--   [4][uid u32][0 positive, 1 negative][error s1]
local function report(packet) reports[#reports + 1] = packet end

local function forget_ancs()
    local ancs = frame.ancs
    if not ancs then return end
    ancs.notification_callback(nil)
    ancs.attributes_callback(nil)
    ancs.app_attributes_callback(nil)
    ancs.action_callback(nil)
    ancs.availability_callback(nil)
end

local function ancs_on()
    local ancs = frame.ancs
    if not ancs then error('this firmware has no notifications', 0) end
    notifications_on = true
    ancs.availability_callback(function(available) report(string.char(ANCS, 0, available and 1 or 0)) end)
    ancs.attributes_callback(function(r)
        local room = chunk_size() - 7
        for id, name in ipairs(ANCS_FIELDS) do
            local text = r[name]
            if text ~= nil then
                text = tostring(text)
                for i = 1, #text, room do
                    report(string.pack('>BBI4B', ANCS, 2, r.uid, id) .. text:sub(i, i + room - 1))
                end
            end
        end
        report(string.pack('>BBI4B', ANCS, 2, r.uid, 255) .. tostring(r.error or ''))
    end)
    ancs.app_attributes_callback(function(r)
        report(string.pack('>BBs1s1s1', ANCS, 3, tostring(r.error or ''), r.app_identifier or '',
                           (r.display_name or ''):sub(1, 255)))
    end)
    ancs.action_callback(function(r)
        report(string.pack('>BBI4Bs1', ANCS, 4, r.uid, r.action == 'negative' and 1 or 0, tostring(r.error or '')))
    end)
    -- Last: subscribing replays what the phone already holds.
    ancs.notification_callback(function(n)
        local flags = (n.silent and 1 or 0) | (n.important and 2 or 0) | (n.pre_existing and 4 or 0)
                      | (n.positive_action and 8 or 0) | (n.negative_action and 16 or 0)
        report(string.pack('>BBBI4BBBB', ANCS, 1, ANCS_EVENTS[n.event] or 0, n.uid, n.category_id & 0xff,
                           math.min(255, n.category_count or 1), flags, math.min(255, n.dropped or 0)))
    end)
end

-- NOTIFICATIONS: [0] off, [1] on, [2][uid u32] its text, [3][uid u32][0 positive, 1 negative]
-- performs an action, [4][app identifier] the app's name. Answers come as ANCS reports.
local function notifications(payload)
    local op = payload:byte(1)
    if op == 0 then
        notifications_on = false
        forget_ancs()
        return
    elseif op == 1 then
        return ancs_on()
    end
    local ancs = frame.ancs
    if not ancs or not notifications_on then error('notifications are off', 0) end
    local ok, why
    if op == 2 then
        ok, why = ancs.get_notification_attributes((string.unpack('>I4', payload, 2)), ANCS_REQUEST)
    elseif op == 3 then
        ok, why = ancs.perform_action((string.unpack('>I4', payload, 2)),
                                      payload:byte(6) == 1 and 'negative' or 'positive')
    elseif op == 4 then
        ok, why = ancs.get_app_attributes(payload:sub(2))
    else
        error('unknown notifications op ' .. tostring(op), 0)
    end
    if not ok then error(tostring(why), 0) end
end

-- Sound effects and the system ---------------------------------------------

-- The firmware's sfxr presets. A speaker stream pauses for one and starts again after it.
local function play_sound(name, seed, volume, duration_ms)
    if not frame.sound then error('this firmware has no sound effects', 0) end
    if frame.sound.is_playing() then frame.sound.stop() end
    if speaker_on and not speaker_paused then
        try(frame.speaker.stop)
        speaker_paused = true
    end
    local opts = { seed = seed, volume = volume, duration_ms = duration_ms }
    local ok, why
    for _ = 1, 10 do -- the speaker can take a moment to be free
        ok, why = frame.sound.play_async(name, opts)
        if ok or not tostring(why):find('busy') then break end
        frame.sleep(0.05)
    end
    if not ok then error(tostring(why or 'sound failed'), 0) end
end

local function resume_speaker()
    speaker_paused = false
    if not speaker_on then return end
    local ok, err = try(frame.speaker.start, speaker_cfg)
    if not ok then
        speaker_on = false
        notice(NOTICE_SPEAKER_FAILED, err)
    end
end

-- SYSTEM: [1][utc seconds u32][milliseconds u16][zone minutes i16] sets the clock;
-- [2] sends SYSTEM_INFO [battery mV u16][level][charging][total u32][free u32][largest u32][lua u32].
local function system(payload)
    local op = payload:byte(1)
    if op == 1 then
        local secs, ms, zone = string.unpack('>I4I2i2', payload, 2)
        local t = secs + ms / 1000
        local before = frame.time.utc()
        frame.time.utc(t)
        clock_shift = clock_shift + (t - before)
        local m = math.abs(zone)
        frame.time.zone(string.format('%s%02d:%02d', zone < 0 and '-' or '+', m // 60, m % 60))
    elseif op == 2 then
        local mem = frame.memory and frame.memory() or {}
        local ok, level = try(frame.battery_level)
        level = (ok and type(level) == 'number') and math.max(0, math.min(100, math.floor(level))) or 0
        local mv = frame.battery_voltage and frame.battery_voltage() or 0
        send(string.pack('>BI2BBI4I4I4I4', SYSTEM_INFO, math.floor(mv + 0.5), level, charging() and 1 or 0,
                         mem.total or 0, mem.free or 0, mem.largest or 0, mem.lua or 0), 1)
    else
        error('unknown system op ' .. tostring(op), 0)
    end
end

local function handle(kind, payload)
    if kind == SCREEN then
        message_until = nil
        draw(parse_rows(payload))
    elseif kind == DRAW then
        message_until = nil
        local ok, err = try(paint, payload)
        if not ok then notice(NOTICE_DRAW, err) end
    elseif kind == MIC then
        wake_mic_until = nil -- the phone has taken over a microphone started on waking
        if payload:byte(1) == 1 then
            -- [on][rate/1000][codec][flags]; the two-byte form is PCM without echo cancelling
            start_mic(payload:byte(2) == 8 and 8000 or 16000, payload:byte(3) or 0, payload:byte(4) or 0, 0)
        else
            stop_mic()
        end
    elseif kind == TAKE_PHOTO then
        start_photo(payload)
    elseif kind == SENSE then
        -- [IMU interval in 10 ms, 0 off]
        imu_every = (payload:byte(1) or 0) / 100
        next_imu = 0
    elseif kind == CAMERA_CONTROL then
        local ok, err = try(camera_control, payload)
        if not ok then notice(NOTICE_CAMERA, err) end
    elseif kind == MANUAL_EXPOSURE or kind == AUTO_EXPOSURE or kind == AUTO_EXPOSURE_STEP or kind == METERING then
        local ok, err = try(exposure, kind, payload)
        if not ok then notice(NOTICE_CAMERA, err) end
    elseif kind == NOTIFICATIONS then
        local ok, err = try(notifications, payload)
        if not ok then notice(NOTICE_NOTIFICATIONS, err) end
    elseif kind == SOUND then
        -- [volume 0-100][duration ms u16][seed u32][preset name]
        local ok, err = try(function()
            local volume, duration, seed = string.unpack('>BI2I4', payload)
            play_sound(payload:sub(8), seed, volume, duration)
        end)
        if not ok then notice(NOTICE_SOUND, err) end
    elseif kind == SOUND_EFFECT then
        local ok, err = try(function() play_sound(payload:sub(5), (string.unpack('>I4', payload))) end)
        if not ok then notice(NOTICE_SOUND, err) end
    elseif kind == SYSTEM then
        local ok, err = try(system, payload)
        if not ok then notice(NOTICE_SYSTEM, err) end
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

-- Whole messages data.lua has put together, in the order they came.
function take_messages() -- assigns the local declared above standby()
    for _, item in ipairs(data.process_raw_items()) do inbox[#inbox + 1] = item end
end

-- Half messages from a link or a sleep that ended are dropped.
function forget_partials() -- assigns the local declared above standby()
    for code in pairs(data.app_data_accum) do data.app_data_accum[code] = nil end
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
    take_messages()
    forget_partials()
    inbox, outbox, reports, press_deadline = {}, {}, {}, nil
    imu_every = 0
    if was_busy or next(rows) then local_message('PHONE LOST', 'WAITING') end
end

local function step()
    local linked = frame.bluetooth.is_connected()
    if connected and not linked then phone_gone() end
    connected = linked

    take_messages()
    while #inbox > 0 do
        last_activity = now()
        local item = table.remove(inbox, 1)
        handle(item[1], item[2])
    end

    if #outbox > 0 then last_activity = now() end
    while #outbox > 0 do
        local event = table.remove(outbox, 1)
        if linked and send(string.char(event[1], event[2]), 1) then
            if event[1] == CLICK then press_deadline = now() + 4 end
        else
            local_message('NO PHONE', 'CONNECTED')
        end
    end

    while #reports > 0 do
        if not (linked and send(table.remove(reports, 1), 1)) then reports = {} end
    end
    if speaker_paused and not frame.sound.is_playing() then resume_speaker() end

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
    if imu_every > 0 and linked and now() >= next_imu then
        next_imu = now() + imu_every
        try(imu.send_imu_data, IMU)
    end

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
-- wake, bit3 standby, bit4 display pan, bit5 charging report, bit6 exposure
-- control (frame.camera.auto), bit7 picture controls (frame.camera.mpix).
local function capabilities()
    local caps = 0
    if frame.speaker then caps = caps | 1 end
    if frame.microphone.aec then caps = caps | 2 end
    if frame.microphone.aad_callback then caps = caps | 4 end
    if frame.standby then caps = caps | 8 end
    if frame.display.set_pan then caps = caps | 16 end
    if frame.battery_charging then caps = caps | 32 end
    if frame.camera.auto then caps = caps | 64 end
    if frame.camera.mpix then caps = caps | 128 end
    return caps
end

local function forget_callbacks()
    frame.bluetooth.receive_callback(nil)
    frame.button.single(nil)
    frame.button.double(nil)
    frame.button.long(nil)
    pcall(frame.imu.tap_callback, nil)
    pcall(forget_ancs)
end

local function run()
    -- data.lua registered its own receive callback when it was required.
    frame.button.single(queue_click(1))
    frame.button.double(queue_click(2))
    frame.button.long(queue_click(3))
    try(frame.imu.tap_callback, function(kind) outbox[#outbox + 1] = { TAP, TAP_KINDS[kind] or 1 } end)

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
