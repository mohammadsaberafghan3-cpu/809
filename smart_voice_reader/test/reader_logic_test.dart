import 'package:flutter_test/flutter_test.dart';
import 'package:smart_voice_reader/main.dart';

void main() {
  test('speech splitter returns no empty chunks', () {
    expect(splitForSpeech('   '), isEmpty);
  });

  test('speech splitter keeps Persian sentences and splits long text', () {
    final chunks = splitForSpeech('سلام. حال شما چطور است؟', maxCharacters: 20);
    expect(chunks, isNotEmpty);
    expect(chunks.every((chunk) => chunk.isNotEmpty), isTrue);
  });

  test('speech splitter respects maximum chunk length', () {
    final chunks = splitForSpeech('الف' * 2500, maxCharacters: 500);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((chunk) => chunk.length <= 500), isTrue);
  });
}
