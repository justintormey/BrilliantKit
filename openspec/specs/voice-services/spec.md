# voice-services Specification

## Purpose
How each AI voice service is a separate, optional product with its own features, what every one of them does the same on the glasses, and what the ElevenLabs product does.

## Requirements

### Requirement: One optional product per service
The glasses product SHALL contain no AI service code, and each voice service SHALL be a separate product that an app adds only if it uses that service.

#### Scenario: Glasses only
- **WHEN** an app adds only the glasses product
- **THEN** it builds and drives the glasses, and contains no Gemini or ElevenLabs code

#### Scenario: One service
- **WHEN** an app adds only the ElevenLabs product
- **THEN** it builds with no Gemini code, and the other way round

### Requirement: Each service offers its own features
Each service product SHALL expose the features that service has, under that service's own names, and SHALL NOT offer features the service lacks.

#### Scenario: Search
- **WHEN** a developer looks for web search
- **THEN** the Gemini product offers it and the ElevenLabs product has no search setting

#### Scenario: Ending by voice
- **WHEN** the user says goodbye in an ElevenLabs conversation
- **THEN** ElevenLabs' own end-call ends it, and the session ends normally

### Requirement: Same glasses behaviour with every service
Every service product SHALL use the glasses the same way: microphone from the glasses or the iPhone, replies on the glasses' speaker or the iPhone, the reply revealed on the lens, hush, mute and photos. Every halo-glasses requirement about replies and talking over them SHALL hold for each service.

#### Scenario: Talking over a reply
- **WHEN** someone talks over a reply on the glasses, with Gemini or with ElevenLabs
- **THEN** the reply stops within 1 second and what they said is answered

#### Scenario: No glasses
- **WHEN** a conversation starts with either service and no glasses are ready
- **THEN** it uses the iPhone's microphone and speaker

### Requirement: ElevenLabs with the user's own key
The ElevenLabs product SHALL work with an API key the user enters, without the app developer running a server, and SHALL never put the key in a URL, a log or an error.

#### Scenario: First conversation
- **WHEN** a user with a new ElevenLabs key starts their first conversation
- **THEN** the kit sets up a private agent for them, and the conversation starts within 10 seconds

#### Scenario: Later conversations
- **WHEN** the same user starts another conversation
- **THEN** the same agent is reused and nothing new is created in their account

#### Scenario: Bad key
- **WHEN** the key is wrong or has no access to agents
- **THEN** the conversation does not start and the user is told the key was refused, without the key appearing in the message

#### Scenario: The app's own agent
- **WHEN** an app passes an agent it set up itself
- **THEN** the kit uses that agent and creates nothing

### Requirement: ElevenLabs keeps little
The agent the kit sets up SHALL not record the user's voice and SHALL keep conversations for the shortest period the user's plan allows, which the README states.

#### Scenario: New agent's settings
- **WHEN** the kit sets up an agent
- **THEN** reading it back shows voice recording off and the short retention period

### Requirement: ElevenLabs conversation
The ElevenLabs product SHALL stream speech both ways, report what each side said, stop a reply when the user talks over it, run the app's own tools, and recover from a dropped connection.

#### Scenario: Transcripts
- **WHEN** the user speaks and the agent answers
- **THEN** the app receives the user's words and the agent's words

#### Scenario: Barge-in
- **WHEN** ElevenLabs reports the user interrupted
- **THEN** no reply audio from before the interruption plays afterwards, and the lens shows only what was actually said

#### Scenario: An app tool
- **WHEN** an app declares a tool and the user asks for something it does
- **THEN** the app receives the call with its arguments, and its answer is used in the spoken reply

#### Scenario: A dropped connection
- **WHEN** the connection to ElevenLabs drops mid-conversation
- **THEN** the kit reconnects within 5 seconds into a new conversation that is told what was said so far, or ends the session with a reason after 3 failed tries

### Requirement: Photos on ElevenLabs
The ElevenLabs product SHALL send the glasses' photo to the model when it asks to look, and SHALL tell the model plainly when the photo could not be taken or sent.

#### Scenario: Looking
- **WHEN** the user asks "what am I looking at?" in an ElevenLabs conversation with glasses ready
- **THEN** the glasses take a photo and the agent's answer describes it

#### Scenario: No photo
- **WHEN** the photo fails or the upload is refused
- **THEN** the agent is told there is no photo and says so instead of making up an answer
