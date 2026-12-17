# Contributing to BrilliantKit

Thanks for helping. The most useful thing right now is a run on real glasses: the kit has been tested only in Brilliant's emulator. Use the [hardware report](https://github.com/justintormey/BrilliantKit/issues/new?template=hardware-report.yml), even if everything worked.

## Before you change code

- For a bug fix, open a pull request directly.
- For a new feature or a change to how something behaves, open an issue first so we can agree on what it should do. Behaviour is written down in [openspec/specs](openspec/specs) as requirements with WHEN/THEN scenarios; a feature change updates them.
- Read [docs/design.md](docs/design.md). It records firmware behaviour that is easy to get wrong.

## Running the tests

```bash
Tools/halo-emulator/run.sh            # everything, about 6 minutes
```

It needs Python 3.10 or newer, Xcode 26 or newer and an iPhone simulator, and ports 18765, 18766, 18770 and those plus 1000 free. It first tests the glasses program (`halo_app.lua`) in Brilliant's [halo-emulator](https://pypi.org/project/halo-emulator/), then runs the Swift tests against two virtual Halos (`bridge.py`) and a stand-in Gemini (`fake_gemini.py`). The virtual-Halo Swift tests are skipped unless `VIRTUAL_HALO` is set, which `run.sh` does.

Quicker loops:

```bash
cd Tools/halo-emulator && .venv/bin/python -m pytest -q -p no:cacheprovider   # the glasses program only (run.sh makes .venv)
xcodebuild test -scheme BrilliantKit-Package -destination 'platform=iOS Simulator,name=iPhone 17'   # Swift unit tests only; use any iPhone simulator you have
```

Continuous integration runs the glasses-program tests and compiles the package and all its Swift tests on every pull request. It does not run the Swift tests, because several need sound hardware that GitHub's Macs lack, so run `run.sh` yourself before asking for review.

## Rules for changes

- A change to `halo_app.lua` needs a Python test in `Tools/halo-emulator/test_halo_app.py` and, when the phone side changes too, a virtual-Halo test in `Tests/BrilliantKitTests/VirtualHaloTests.swift`.
- Message codes live in three places that must agree: `BrilliantMessageType` in Swift, `halo_app.lua`, and the emulator tools.
- No third-party Swift dependencies. Vendored code (`Sources/CLC3`) stays unmodified; see its `VENDORED.md`.
- Never put an API key, token or personal data in code, tests or logs.
- Versions follow [Semantic Versioning](https://semver.org/). A pull request that changes behaviour adds a line to the top of [CHANGELOG.md](CHANGELOG.md); the maintainer sets the version when releasing.

## Licence

By contributing you agree that your contribution is licensed under the [MIT licence](LICENSE).
