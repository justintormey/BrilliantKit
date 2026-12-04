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
Text sent to a Halo SHALL stay inside the visible circle and leave nothing behind.

#### Scenario: A long line
- **WHEN** text longer than a row is shown
- **THEN** it wraps between words and every lit pixel is inside the circle

#### Scenario: A shorter message follows a longer one
- **WHEN** a second screen is drawn
- **THEN** no pixels from the first remain

### Requirement: One photo on request
The kit SHALL take a photo only when asked, and SHALL report a photo that fails.

#### Scenario: A photo works
- **WHEN** a photo is requested
- **THEN** one complete picture arrives and the camera goes back to sleep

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
The glasses SHALL send sound only between a start and a stop.

#### Scenario: Idle
- **WHEN** the program is running and the microphone has not been started
- **THEN** no sound is sent

#### Scenario: The phone goes away
- **WHEN** the link drops while the microphone is on
- **THEN** the glasses stop the microphone and the camera themselves
