# Smart Voice Reader

An Android-first Persian RTL document reader with real device Text-to-Speech.

## Current implementation

- Real Android TTS through the installed Android speech engine.
- Language choices: Persian (fa-IR), Arabic (ar-SA), and English (en-US).
- Runtime checks for language availability; the app reports missing voices instead of pretending they exist.
- Import and persistent storage for PDF, EPUB, TXT, and DOCX files.
- Text extraction from text-based PDFs, EPUB, TXT, and DOCX.
- Long text is split into smaller speech chunks.
- Playback controls and adjustable speech rate.
- Imported document library with reopen and delete actions.

## Important limitations

- Offline speech depends on the Android TTS engine and installed offline voice data. Language availability varies by phone and engine.
- Scanned/image-only PDFs need OCR. OCR is not yet included in this initial build; the app must report when a PDF has no extractable text rather than claiming it was read.
- PDF password support is attempted through the PDF engine's password provider; compatibility depends on the PDF encryption type.
- Background playback, audio notifications, and exported audio files are not yet implemented.

## Build

The GitHub Actions workflow creates the Android platform project, runs Flutter analysis and tests, builds a release APK, and uploads it as a workflow artifact.
