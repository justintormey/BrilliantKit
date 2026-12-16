# halo-glasses Specification

## Purpose
Choosing, connecting to, drawing on, listening to and photographing with a Halo.

## Requirements

### Requirement: Choose the right glasses
The kit SHALL connect only to the pair the user chose.

#### Scenario: Two pairs are on
- **WHEN** no pair has been chosen and two are in range
- **THEN** both are listed by name and neither is connected until one is picked

#### Scenario: A pair was chosen before
- **WHEN** a chosen pair exists and another pair is in range
- **THEN** only the chosen pair is connected

### Requirement: Connected means running
The kit SHALL report ready only after the glasses program says it started.

#### Scenario: The program does not start
- **WHEN** the files upload but no ready message arrives within 5 seconds
- **THEN** the state is not ready and the error says so

#### Scenario: The link drops
- **WHEN** a ready pair disconnects without being asked to
- **THEN** the state stops being ready at once and the kit keeps trying to reconnect to that pair

### Requirement: Readable on a round screen
Text sent to a Halo SHALL stay inside the visible circle, leave nothing behind, and show after standby.

#### Scenario: A long line
- **WHEN** text longer than a row is shown
- **THEN** it wraps between words and every lit pixel is inside the circle

#### Scenario: A shorter message follows a longer one
- **WHEN** a second screen is drawn
- **THEN** no pixels from the first remain

#### Scenario: After standby
- **WHEN** the glasses wake and the lens refuses to turn on at first
- **THEN** the text shows within 1 second

#### Scenario: Left on by the last program
- **WHEN** the program starts and the lens was left on
- **THEN** the lens is off until there is something to show

### Requirement: One photo on request
The kit SHALL take a photo only when asked, after a pause in the reply, and SHALL report a photo that fails.

#### Scenario: A photo works
- **WHEN** a photo is requested
- **THEN** one complete picture arrives and the camera goes back to sleep

#### Scenario: While the glasses speak
- **WHEN** an app asks for a photo that may wait for a pause while the glasses' speaker is playing a reply
- **THEN** it is taken at the next pause, or after 2.5 seconds at most

#### Scenario: A photo fails
- **WHEN** the camera errors, data is missing, or 12 seconds pass
- **THEN** the request fails with a reason and no partial picture is delivered

### Requirement: Button and taps
The kit SHALL report each press and tap once.

#### Scenario: Single and double press
- **WHEN** the button is pressed once, then twice quickly
- **THEN** the app gets one single event and one double event

#### Scenario: The phone does not answer
- **WHEN** the button is pressed and the phone does not respond within 4 seconds
- **THEN** the lens says so

### Requirement: Microphone only when on
The glasses SHALL send sound only between a start and a stop, or after a wake the app asked to listen on.

#### Scenario: Idle
- **WHEN** the program is running and the microphone has not been started
- **THEN** no sound is sent

#### Scenario: Woken to listen
- **WHEN** the glasses wake on the button or a voice with listen-on-wake set, and the app does not start the microphone within 5 seconds
- **THEN** the microphone stops

#### Scenario: The phone goes away
- **WHEN** the link drops while the microphone is on
- **THEN** the glasses stop the microphone, speaker and camera themselves

### Requirement: Replies through the glasses
The kit SHALL play reply audio through a Halo's speaker when the app asks for it, and through the iPhone otherwise.

#### Scenario: Glasses with a speaker
- **WHEN** a conversation runs on a Halo and replies are set to play on the glasses
- **THEN** the reply is heard from the glasses, starting within 1.5 seconds of the first reply audio (up to 700 ms prebuffer, 200 ms lead-in, 100 ms cushion, amp), and the iPhone plays nothing

#### Scenario: No glasses, or the speaker fails
- **WHEN** no glasses are connected, or the glasses' speaker reports a failure
- **THEN** the rest of the conversation plays on the iPhone

#### Scenario: Never faster than the glasses can play
- **WHEN** a 30 second reply arrives faster than real time
- **THEN** the glasses report no rejected audio

### Requirement: Talk over a reply on the glasses
The kit SHALL keep sending the glasses' echo-cancelled microphone to the model while the glasses speak.

#### Scenario: Interrupting
- **WHEN** someone talks while a reply plays on the glasses
- **THEN** the reply stops within 1 second and what they said is answered

#### Scenario: No echo cancelling
- **WHEN** the glasses' firmware cannot cancel echo
- **THEN** replies play on the iPhone, so a reply never interrupts itself

#### Scenario: Hush
- **WHEN** the app calls stopSpeaking while the glasses speak
- **THEN** the glasses go silent within 200 milliseconds and the rest of the reply is not played

### Requirement: Compressed microphone
The kit SHALL be able to receive a Halo's microphone as LC3 and hand the app 16 kHz sound.

#### Scenario: LC3 on
- **WHEN** an app asks for LC3
- **THEN** about 4,000 bytes a second cross the link and the app still gets 32,000 bytes a second of 16 kHz sound

#### Scenario: A packet is lost
- **WHEN** one microphone packet is lost
- **THEN** the sound after it is still clear and the gap is filled

#### Scenario: Other apps
- **WHEN** an app does not ask for LC3
- **THEN** it gets plain sound at the rate it asked for, as before

### Requirement: Standby and wake
The kit SHALL put an idle Halo into standby when the app asks, and report how it woke.

#### Scenario: Idle
- **WHEN** the app set an idle time and nothing has happened for that long, even with the phone locked
- **THEN** the glasses stop the microphone, speaker and camera, turn the lens off and enter standby

#### Scenario: Button
- **WHEN** the button is pressed in standby
- **THEN** the app gets one button wake and no separate press

#### Scenario: A voice
- **WHEN** sound wake is on and someone speaks up near the glasses in standby
- **THEN** the app gets a sound wake and what is said from then on is kept until the app starts listening

#### Scenario: The phone goes away
- **WHEN** no phone has been connected for 10 seconds
- **THEN** the glasses enter standby, and wake when the phone connects again

#### Scenario: Charging
- **WHEN** the glasses are on the charger in standby
- **THEN** sound does not wake them, and the button still does

#### Scenario: Still there
- **WHEN** the glasses are in standby and connected
- **THEN** a heartbeat arrives at least every 20 seconds

### Requirement: Battery and charging
The kit SHALL report the battery level and charging state.

#### Scenario: Regular reports
- **WHEN** the glasses are connected, awake or in standby
- **THEN** a report arrives at least every 2 minutes and at once after a wake

#### Scenario: Plugged in
- **WHEN** the charger is connected or removed
- **THEN** the charging state changes within 3 seconds while awake

### Requirement: Firmware check
The kit SHALL read the firmware version at start and say when it is older than 0.8.35.

#### Scenario: Old firmware
- **WHEN** the glasses report 0.8.33
- **THEN** the app gets advice to update with Noa, then forget the glasses in Noa

#### Scenario: Current firmware
- **WHEN** the glasses report 0.8.35 or newer
- **THEN** there is no advice

### Requirement: Text position
The kit SHALL move the lens image to the position the app sets.

#### Scenario: Set and remembered
- **WHEN** the app sets a position and the glasses later reconnect
- **THEN** the image is at that position after each connect

### Requirement: Busy glasses
The kit SHALL retry a write the glasses refuse as full, and never leave half a message behind.

#### Scenario: Full for a moment
- **WHEN** the glasses refuse a write as full up to three times
- **THEN** the write still arrives, once

#### Scenario: A long message breaks
- **WHEN** part of a message in several writes fails
- **THEN** the half message is dropped on the glasses and the whole message is sent again
