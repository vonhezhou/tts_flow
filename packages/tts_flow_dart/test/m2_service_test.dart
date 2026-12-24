import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tts_flow_dart/tts_flow_dart.dart';

void main() {
  group('M2 service', () {
    test('processes requests in FIFO order', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 2,
          chunkDelay: const Duration(milliseconds: 5),
        ),
        defaultOutput: NullOutput(),
      );

      final started = <String>[];
      final sub = service.requestEvents.listen((event) {
        if (event.type == TtsRequestEventType.requestStarted) {
          started.add(event.utteranceId);
        }
      });

      await service.init();

      final streamA = service.speak('first request payload', utteranceId: 'a');
      final streamB = service.speak('second request payload', utteranceId: 'b');

      await streamA.chunks.toList();
      await streamB.chunks.toList();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(started, ['a', 'b']);
      await sub.cancel();
      await service.dispose();
    });

    test('serializes output writes across queued requests', () async {
      final output = _LifecycleTrackingOutput(outputId: 'serial-output');
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 2,
          chunkDelay: const Duration(milliseconds: 2),
        ),
        defaultOutput: output,
      );

      await service.init();
      final first = service.speak('first output write');
      final second = service.speak('second output write');

      await first.chunks.toList();
      await second.chunks.toList();

      expect(output.overlappingSessionAttempted, isFalse);
      expect(output.lifecycle, [
        'init:${first.requestKey}',
        'finalize:${first.requestKey}',
        'init:${second.requestKey}',
        'finalize:${second.requestKey}',
      ]);

      await service.dispose();
    });

    test(
      'enforces engine input limits using user-perceived characters',
      () async {
        final service = TtsFlow(
          engine: _ChunkSpecEngine(
            negotiatedCapabilities: {const Mp3Capability()},
            emittedSpec: const TtsAudioSpec.mp3(),
            maxInputCharacterCount: 1,
          ),
          defaultOutput: NullOutput(),
        );
        await service.init();

        // The combining mark forms one grapheme cluster with the preceding e.
        expect(() => service.speak('e\u0301'), returnsNormally);
        expect(
          () => service.speak('ab'),
          throwsA(
            isA<TtsError>().having(
              (error) => error.code,
              'code',
              TtsErrorCode.maxInputCharacterCountExceeded,
            ),
          ),
        );

        await service.dispose();
      },
    );

    for (final fixed in [false, true]) {
      test('PCM hint respects the synthesis cap, fixed=$fixed', () async {
        final output = _ShortPcmSpeaker();
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'short',
            supportsStreaming: true,
            chunkCount: 1,
          ),
          defaultOutput: output,
          config: fixed
              ? const TtsFlowConfig(
                  synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
                    maxOutstandingPlaybackRequests: 2,
                  ),
                )
              : const TtsFlowConfig(),
        );
        addTearDown(service.dispose);
        await service.init();
        final items = List.generate(7, (i) => service.speak('chunk $i'));
        final limit = fixed ? 2 : 6;
        await items[limit - 1].synthesisResult;
        await Future<void>.delayed(Duration.zero);
        expect(
          output.startedRequestKeys,
          items.take(limit).map((item) => item.requestKey),
        );
        await service.pauseSession();
        output.completePlayback(items.first.requestKey);
        await Future<void>.delayed(Duration.zero);
        expect(output.startedRequestKeys, hasLength(limit));
        await service.resumeSession();
        await items[limit].synthesisResult;
        expect(output.startedRequestKeys.last, items[limit].requestKey);
        await service.stopSession();
        expect(items.any((item) => item.hasActivePlayback), isFalse);
      });
    }

    test('additional lookahead cannot use another output’s capacity', () async {
      final a = _ShortPcmSpeaker();
      final b = _ShortPcmSpeaker();
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'short',
          supportsStreaming: true,
          chunkCount: 1,
        ),
        defaultOutput: a,
      );
      addTearDown(service.dispose);
      await service.init();
      final first = service.speak('one');
      await service.speak('two').synthesisResult;
      final next = service.speak('other', output: b);
      await Future<void>.delayed(Duration.zero);
      expect(b.startedRequestKeys, isEmpty);
      a.completePlayback(first.requestKey);
      await next.synthesisResult;
      expect(b.startedRequestKeys, [next.requestKey]);
    });

    test(
      'bounded playback backlog keeps one request synthesized ahead of playback',
      () async {
        final output = _PlaybackControllableTestOutput(outputId: 'speaker');
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 1,
          ),
          defaultOutput: output,
          config: const TtsFlowConfig(
            synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
              maxOutstandingPlaybackRequests: 2,
            ),
          ),
        );

        await service.init();
        final first = service.speak('first');
        final second = service.speak('second');
        final third = service.speak('third');

        await first.synthesisResult;
        await second.synthesisResult;

        expect(output.startedRequestKeys, [
          first.requestKey,
          second.requestKey,
        ]);

        output.completePlayback(first.requestKey);
        await third.synthesisResult;

        expect(output.startedRequestKeys, [
          first.requestKey,
          second.requestKey,
          third.requestKey,
        ]);

        await service.dispose();
      },
    );

    test(
      'bounded playback backlog releases a synchronous terminal write event',
      () async {
        final output = _PlaybackControllableTestOutput(
          outputId: 'speaker',
          completePlaybackWhenWriteStarts: true,
        );
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 1,
          ),
          defaultOutput: output,
          config: const TtsFlowConfig(
            synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
              maxOutstandingPlaybackRequests: 1,
            ),
          ),
        );

        await service.init();
        final first = service.speak('first');
        final second = service.speak('second');

        await Future.wait([first.synthesisResult, second.synthesisResult]);

        expect(output.startedRequestKeys, [
          first.requestKey,
          second.requestKey,
        ]);
        await service.dispose();
      },
    );

    test('custom synthesis admission policy can be refreshed', () async {
      final policy = _ToggleSynthesisAdmissionPolicy(isOpen: false);
      final output = _TrackingOutput(outputId: 'output');
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 1,
        ),
        defaultOutput: output,
        config: TtsFlowConfig(synthesisAdmissionPolicy: policy),
      );

      await service.init();
      final request = service.speak('wait for admission');
      await Future<void>.delayed(Duration.zero);

      expect(output.consumedChunks, isEmpty);
      expect(policy.lastSnapshot?.pendingRequestCount, 1);
      expect(policy.lastSnapshot?.outstandingPlaybackRequestCount, 0);

      policy.isOpen = true;
      await service.refreshSynthesisAdmission();
      await request.synthesisResult;

      expect(output.consumedChunks, isNotEmpty);
      await service.dispose();
    });

    test('reused utterance IDs retain distinct request handles', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 1,
        ),
        defaultOutput: NullOutput(),
      );
      final started = <TtsRequestEvent>[];
      final subscription = service.requestEvents
          .where((event) => event.type == TtsRequestEventType.requestStarted)
          .listen(started.add);

      await service.init();
      final first = service.speak('first', utteranceId: 'shared-label');
      final second = service.speak('second', utteranceId: 'shared-label');
      final firstHandleEvents = first.events.toList();

      expect(first.requestKey, isNot(second.requestKey));
      expect(first.utteranceId, 'shared-label');
      expect(second.utteranceId, 'shared-label');
      await first.chunks.toList();
      await second.chunks.toList();
      final firstEvents = await firstHandleEvents;

      expect(started, hasLength(2));
      expect(
        started.map((event) => event.utteranceId),
        everyElement('shared-label'),
      );
      expect(started.map((event) => event.requestKey).toSet(), {
        first.requestKey,
        second.requestKey,
      });
      expect(
        firstEvents.map((event) => event.type),
        containsAll(<TtsRequestEventType>[
          TtsRequestEventType.requestQueued,
          TtsRequestEventType.requestStarted,
          TtsRequestEventType.requestSynthesisCompleted,
        ]),
      );
      expect(
        firstEvents.every(
          (event) =>
              event.requestKey == first.requestKey &&
              event.utteranceId == first.utteranceId,
        ),
        isTrue,
      );

      await subscription.cancel();
      await service.dispose();
    });

    test('request chunks have one explicit consumer', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 1,
        ),
        defaultOutput: NullOutput(),
      );

      await service.init();
      final handle = service.speak('single stream consumer');

      expect(handle, isNot(isA<Stream<TtsChunk>>()));
      expect(handle.chunks.isBroadcast, isFalse);
      final chunks = await handle.chunks.toList();
      expect(chunks, isNotEmpty);
      expect(() => handle.chunks.listen((_) {}), throwsA(isA<StateError>()));

      await service.dispose();
    });

    test(
      'request synthesis result exposes the finalized output artifact',
      () async {
        final output = MemoryOutput();
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 2,
          ),
          defaultOutput: output,
        );

        await service.init();
        final handle = service.speak(
          'artifact result',
          utteranceId: 'artifact',
        );
        await handle.chunks.toList();
        final result = await handle.synthesisResult;

        expect(result, isA<TtsSynthesisCompletedResult>());
        final completed = result as TtsSynthesisCompletedResult;
        expect(completed.requestKey, handle.requestKey);
        expect(completed.utteranceId, 'artifact');
        expect(completed.artifact, isA<InMemoryAudioArtifact>());
        expect(
          (completed.artifact as InMemoryAudioArtifact).totalBytes,
          greaterThan(0),
        );

        await service.dispose();
      },
    );

    test('clearQueue cancels pending requests only', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 3,
          chunkDelay: const Duration(milliseconds: 10),
        ),
        defaultOutput: NullOutput(),
      );

      await service.init();

      final active = service.speak('active request', utteranceId: 'active');
      final pending = service.speak('pending request', utteranceId: 'pending');

      await Future<void>.delayed(const Duration(milliseconds: 8));
      final clearedCount = await service.clearQueue();

      expect(clearedCount, 1);
      expect(await active.chunks.toList(), isNotEmpty);
      expect(await pending.chunks.toList(), isEmpty);
      expect(
        await pending.synthesisResult,
        isA<TtsSynthesisStoppedResult>().having(
          (result) => result.reason,
          'reason',
          TtsSynthesisStopReason.queueCleared,
        ),
      );

      await service.dispose();
    });

    test(
      'stopCurrent stops active request and next request proceeds',
      () async {
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 8,
            chunkDelay: const Duration(milliseconds: 5),
          ),
          defaultOutput: NullOutput(),
        );

        final events = <TtsRequestEvent>[];
        final sub = service.requestEvents.listen(events.add);

        await service.init();

        final longStream = service.speak(
          'this is a long request payload',
          utteranceId: 'long',
        );
        final nextStream = service.speak('next request', utteranceId: 'next');

        await Future<void>.delayed(const Duration(milliseconds: 12));
        await service.stopActiveSynthesis();

        await longStream.chunks.toList();
        await nextStream.chunks.toList();

        expect(
          await longStream.synthesisResult,
          isA<TtsSynthesisStoppedResult>().having(
            (result) => result.reason,
            'reason',
            TtsSynthesisStopReason.requested,
          ),
        );

        expect(
          events.any(
            (event) =>
                event.utteranceId == 'long' &&
                event.type == TtsRequestEventType.requestSynthesisStopped,
          ),
          isTrue,
        );

        final nextStartedIndex = events.indexWhere(
          (event) =>
              event.utteranceId == 'next' &&
              event.type == TtsRequestEventType.requestStarted,
        );
        expect(nextStartedIndex, isNonNegative);

        await sub.cancel();
        await service.dispose();
      },
    );

    test(
      'requestSynthesisFailed event includes output failure details',
      () async {
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 2,
            chunkDelay: const Duration(milliseconds: 2),
          ),
          defaultOutput: MulticastOutput(
            outputs: [
              MemoryOutput(outputId: 'memory'),
              _AlwaysFailOutput(outputId: 'fail-output'),
            ],
            errorPolicy: MulticastOutputErrorPolicy.failFast,
          ),
        );

        TtsRequestEvent? failedEvent;
        final sub = service.requestEvents.listen((event) {
          if (event.type == TtsRequestEventType.requestSynthesisFailed) {
            failedEvent = event;
          }
        });

        await service.init();

        final stream = service.speak(
          'fail through output',
          utteranceId: 'output-fail',
        );

        await expectLater(stream.chunks.toList(), throwsA(isA<TtsError>()));
        expect(
          await stream.synthesisResult,
          isA<TtsSynthesisFailedResult>().having(
            (result) => result.error.code,
            'error code',
            TtsErrorCode.outputWriteFailed,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(failedEvent, isNotNull);
        expect(failedEvent!.outputId, 'fail-output');
        expect(failedEvent!.outputError, isNotNull);
        expect(failedEvent!.outputError!.code, TtsErrorCode.outputWriteFailed);

        await sub.cancel();
        await service.dispose();
      },
    );

    for (final early in [false, true]) {
      test('PCM early opening=$early applies only to idle playback', () async {
        final output = _PlaybackControllableTestOutput(outputId: 'speaker');
        final opened = <bool>[];
        final flow = TtsFlow(
          engine: _ChunkSpecEngine(
            negotiatedCapabilities: {
              PcmCapability(
                sampleRatesHz: {24000},
                bitsPerSample: {16},
                channels: {1},
                encodings: {PcmEncoding.signedInt},
              ),
            },
            emittedSpec: const TtsAudioSpec.pcm(
              PcmDescriptor(
                sampleRateHz: 24000,
                bitsPerSample: 16,
                channels: 1,
              ),
            ),
            beforeAudio: (request) =>
                opened.add(output.hasActivePlayback(request.requestKey)),
          ),
          defaultOutput: output,
          config: TtsFlowConfig(openPcmPlaybackEarly: early),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final first = flow.speak('one');
        final second = flow.speak('two');
        expect(await first.synthesisResult, isA<TtsSynthesisCompletedResult>());
        expect(
          await second.synthesisResult,
          isA<TtsSynthesisCompletedResult>(),
        );
        expect(opened, [early, false]);
        expect(output.startedRequestKeys, [
          first.requestKey,
          second.requestKey,
        ]);
      });
    }

    test(
      'early PCM cancels the open write on a conflicting first format',
      () async {
        final output = _PlaybackControllableTestOutput(outputId: 'speaker');
        final flow = TtsFlow(
          engine: _ChunkSpecEngine(
            negotiatedCapabilities: {PcmCapability.wav()},
            emittedSpec: const TtsAudioSpec.mp3(),
          ),
          defaultOutput: output,
          config: const TtsFlowConfig(openPcmPlaybackEarly: true),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final handle = flow.speak('mismatch');
        expect(await handle.synthesisResult, isA<TtsSynthesisFailedResult>());
        expect(output.startedRequestKeys, [handle.requestKey]);
        expect(output.hasActivePlayback(handle.requestKey), isFalse);
      },
    );

    test('starts output writing using first chunk audioSpec', () async {
      final output = _TrackingOutput(outputId: 'tracking-output');
      final service = TtsFlow(
        engine: _ChunkSpecEngine(
          negotiatedCapabilities: {PcmCapability.wav(), const Mp3Capability()},
          emittedSpec: const TtsAudioSpec.mp3(),
        ),
        defaultOutput: output,
      );

      await service.init();
      service.preferredFormat = TtsAudioFormat.pcm;

      final chunks = await service
          .speak('hello', utteranceId: 'chunk-spec-init')
          .chunks
          .toList();

      expect(chunks, hasLength(1));
      expect(chunks.single, isA<TtsAudioChunk>());
      expect(
        (chunks.single as TtsAudioChunk).audioSpec.format,
        TtsAudioFormat.mp3,
      );
      expect(output.lastInitAudioSpec, isNotNull);
      expect(output.lastInitAudioSpec!.format, TtsAudioFormat.mp3);

      await service.dispose();
    });

    test(
      'fails during negotiation when multicast children have disjoint PCM',
      () async {
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 2,
            chunkDelay: const Duration(milliseconds: 2),
          ),
          defaultOutput: MulticastOutput(
            outputs: [
              _PcmOnlyOutput(outputId: 'pcm-16k', sampleRatesHz: {16000}),
              _PcmOnlyOutput(outputId: 'pcm-24k', sampleRatesHz: {24000}),
            ],
            errorPolicy: MulticastOutputErrorPolicy.failFast,
          ),
        );

        await service.init();

        final stream = service.speak(
          'disjoint constraints',
          utteranceId: 'pcm-disjoint',
        );

        await expectLater(
          stream.chunks.toList(),
          throwsA(
            isA<TtsError>().having(
              (error) => error.code,
              'code',
              TtsErrorCode.formatNegotiationFailed,
            ),
          ),
        );

        await service.dispose();
      },
    );

    test('continueOnError keeps pending queue after active failure', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 2,
          chunkDelay: const Duration(milliseconds: 2),
        ),
        defaultOutput: _FailFirstOutput(
          outputId: 'selective-fail',
          remainingFailures: 1,
        ),
        config: const TtsFlowConfig(
          queueFailurePolicy: TtsQueueFailurePolicy.continueOnError,
        ),
      );

      final events = <TtsRequestEvent>[];
      final sub = service.requestEvents.listen(events.add);

      await service.init();

      final first = service.speak('this will fail', utteranceId: 'first');
      final second = service.speak(
        'this should still run',
        utteranceId: 'second',
      );

      await expectLater(first.chunks.toList(), throwsA(isA<TtsError>()));
      final secondChunks = await second.chunks.toList();

      expect(secondChunks, isNotEmpty);
      expect(
        events.any(
          (event) =>
              event.utteranceId == 'second' &&
              event.type == TtsRequestEventType.requestSynthesisCompleted,
        ),
        isTrue,
      );

      await sub.cancel();
      await service.dispose();
    });

    test('pause while idle defers start until resume', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 2,
          chunkDelay: const Duration(milliseconds: 5),
        ),
        defaultOutput: NullOutput(),
      );

      final started = <String>[];
      final sub = service.requestEvents.listen((event) {
        if (event.type == TtsRequestEventType.requestStarted) {
          started.add(event.utteranceId);
        }
      });

      await service.init();

      await service.pauseQueue();
      expect(service.isQueuePaused, isTrue);

      final first = service.speak('first queued', utteranceId: 'paused-1');
      final second = service.speak('second queued', utteranceId: 'paused-2');

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(started, isEmpty);

      await service.resumeQueue();
      expect(service.isQueuePaused, isFalse);

      await first.chunks.toList();
      await second.chunks.toList();

      expect(started, ['paused-1', 'paused-2']);

      await sub.cancel();
      await service.dispose();
    });

    test('pausing the queue does not delay active synthesis output', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 4,
          chunkDelay: const Duration(milliseconds: 5),
        ),
        defaultOutput: NullOutput(),
      );
      final started = <String>[];
      final subscription = service.requestEvents
          .where((event) => event.type == TtsRequestEventType.requestStarted)
          .listen((event) => started.add(event.utteranceId));

      await service.init();
      final active = service.speak('active request', utteranceId: 'active');
      final pending = service.speak('pending request', utteranceId: 'pending');

      await Future<void>.delayed(const Duration(milliseconds: 8));
      await service.pauseQueue();

      expect(
        await active.chunks.toList().timeout(const Duration(milliseconds: 200)),
        isNotEmpty,
      );
      expect(started, ['active']);

      await service.resumeQueue();
      expect(await pending.chunks.toList(), isNotEmpty);

      await subscription.cancel();
      await service.dispose();
    });

    test(
      'successful finalization keeps the artifact despite a late stop',
      () async {
        final sealing = Completer<void>();
        final release = Completer<void>();
        final output = _CaptureCancelOutput()
          ..onFinish = () {
            sealing.complete();
            return release.future;
          };
        final service = TtsFlow(
          engine: SineTtsEngine(engineId: 'fixture', supportsStreaming: true),
          defaultOutput: output,
        );
        await service.init();
        addTearDown(service.dispose);
        final request = service.speak('commit');
        await sealing.future;
        await request.stopSynthesis();
        release.complete();
        final result =
            await request.synthesisResult as TtsSynthesisCompletedResult;
        expect(
          (result.artifact as InMemoryAudioArtifact).totalBytes,
          greaterThan(0),
        );
        expect(output.lastCancelReason, isNull);
      },
    );

    test('stopCurrent forwards stopCurrent cancel reason to output', () async {
      final output = _CaptureCancelOutput();
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 8,
          chunkDelay: const Duration(milliseconds: 5),
        ),
        defaultOutput: output,
      );

      await service.init();

      final longStream = service.speak(
        'long request',
        utteranceId: 'cancel-reason',
      );

      await Future<void>.delayed(const Duration(milliseconds: 12));
      await service.stopActiveSynthesis();
      await longStream.chunks.toList();

      expect(output.lastCancelReason, CancelReason.stopCurrent);
      await service.dispose();
    });

    test(
      'dispose during paused active request forwards serviceDispose reason',
      () async {
        final output = _CaptureCancelOutput();
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 20,
            chunkDelay: const Duration(milliseconds: 5),
          ),
          defaultOutput: output,
        );

        await service.init();

        final stream = service.speak(
          'this request should be canceled by service dispose while paused',
          utteranceId: 'dispose-paused',
        );

        await Future<void>.delayed(const Duration(milliseconds: 12));
        await service.pauseQueue();
        await Future<void>.delayed(const Duration(milliseconds: 12));
        await service.dispose();

        final chunks = await stream.chunks.toList();
        expect(chunks, isNotNull);
        expect(output.lastCancelReason, CancelReason.serviceDispose);
      },
    );

    test(
      'dispose retains outputs until a cancellation-delayed engine exits',
      () async {
        final output = _LifecycleTrackingOutput(outputId: 'shutdown-order');
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'delayed-engine',
            supportsStreaming: true,
            chunkCount: 1,
            chunkDelay: const Duration(milliseconds: 60),
          ),
          defaultOutput: output,
          config: const TtsFlowConfig(
            activeSynthesisShutdownTimeout: Duration(milliseconds: 1),
          ),
        );
        await service.init();
        final request = service.speak('delayed shutdown');

        await Future<void>.delayed(const Duration(milliseconds: 5));
        final stopwatch = Stopwatch()..start();
        await service.dispose();
        stopwatch.stop();

        expect(
          stopwatch.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 35)),
        );
        expect(output.disposeCount, 1);
        expect(await request.synthesisResult, isA<TtsSynthesisStoppedResult>());
      },
    );

    test('service exposes engine available voices and defaults', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(engineId: 'fake-engine', supportsStreaming: true),
        defaultOutput: NullOutput(),
      );

      await service.init();

      final voices = await service.getAvailableVoices();
      final defaultVoice = await service.getDefaultVoice();
      final localeDefault = await service.getDefaultVoiceForLocale('en-US');

      expect(voices, isNotEmpty);
      expect(defaultVoice.voiceId, isNotEmpty);
      expect(localeDefault.voiceId, isNotEmpty);
      expect(service.voice, isNotNull);

      service.speed = 1.1;
      service.pitch = 0.9;
      service.volume = 0.8;
      service.sampleRateHz = 24000;
      service.preferredFormat = TtsAudioFormat.pcm;
      expect(service.speed, 1.1);
      expect(service.pitch, 0.9);
      expect(service.volume, 0.8);
      expect(service.sampleRateHz, 24000);

      final streamedChunks = await service
          .speak(
            'request uses service defaults',
            utteranceId: 'defaults-applied',
            params: const {'style': 'news', 'emotion': 'calm'},
          )
          .chunks
          .toList();
      expect(streamedChunks, isNotEmpty);

      await service.dispose();
    });

    test('speak requires init before usage', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(engineId: 'fake-engine', supportsStreaming: true),
        defaultOutput: NullOutput(),
      );

      expect(
        () => service.speak('call before init', utteranceId: 'not-ready'),
        throwsStateError,
      );

      await service.dispose();
    });

    test(
      'requestSynthesisCompleted is write-based and playback completion is separate',
      () async {
        final output = _PlaybackAwareTestOutput(
          outputId: 'playback-aware',
          playbackCompletionDelay: const Duration(milliseconds: 30),
        );
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 2,
            chunkDelay: const Duration(milliseconds: 2),
          ),
          defaultOutput: output,
        );

        final events = <TtsRequestEvent>[];
        final sub = service.requestEvents.listen(events.add);

        await service.init();
        final request = service.speak('hello', utteranceId: 'playback-split');
        await request.chunks.toList();

        await Future<void>.delayed(const Duration(milliseconds: 60));

        final completedIndex = events.indexWhere(
          (event) =>
              event.utteranceId == 'playback-split' &&
              event.type == TtsRequestEventType.requestSynthesisCompleted,
        );
        final playbackCompletedIndex = events.indexWhere(
          (event) =>
              event.utteranceId == 'playback-split' &&
              event.type == TtsRequestEventType.requestPlaybackCompleted,
        );

        expect(completedIndex, isNonNegative);
        expect(playbackCompletedIndex, greaterThan(completedIndex));

        final playbackEvent =
            events[playbackCompletedIndex.clamp(0, events.length - 1)];
        expect(playbackEvent.outputId, 'playback-aware');
        expect(playbackEvent.playbackId, 'playback-${request.requestKey}');
        expect(playbackEvent.playedDuration, isNotNull);
        expect(playbackEvent.playedDuration!, greaterThan(Duration.zero));

        await sub.cancel();
        await service.dispose();
      },
    );

    test(
      'requestPlaybackFailed is separate from completed synthesis',
      () async {
        final output = _PlaybackAwareTestOutput(
          outputId: 'playback-aware',
          playbackCompletionDelay: null,
          playbackFailureDelay: const Duration(milliseconds: 30),
        );
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 2,
            chunkDelay: const Duration(milliseconds: 2),
          ),
          defaultOutput: output,
        );

        final events = <TtsRequestEvent>[];
        final sub = service.requestEvents.listen(events.add);

        await service.init();
        final request = service.speak('hello', utteranceId: 'playback-failed');
        await request.chunks.toList();
        await Future<void>.delayed(const Duration(milliseconds: 60));

        final completedIndex = events.indexWhere(
          (event) =>
              event.utteranceId == 'playback-failed' &&
              event.type == TtsRequestEventType.requestSynthesisCompleted,
        );
        final playbackFailedIndex = events.indexWhere(
          (event) =>
              event.utteranceId == 'playback-failed' &&
              event.type == TtsRequestEventType.requestPlaybackFailed,
        );

        expect(completedIndex, isNonNegative);
        expect(playbackFailedIndex, greaterThan(completedIndex));
        final playbackEvent =
            events[playbackFailedIndex.clamp(0, events.length - 1)];
        expect(playbackEvent.state, isNull);
        expect(playbackEvent.outputId, 'playback-aware');
        expect(playbackEvent.playbackId, 'playback-${request.requestKey}');
        expect(playbackEvent.error?.code, TtsErrorCode.outputPlaybackFailed);

        await sub.cancel();
        await service.dispose();
      },
    );

    test(
      'session holds admission across request outputs and preserves queue pause',
      () async {
        final speaker = _PlaybackControllableTestOutput(outputId: 'one');
        final other = _PlaybackControllableTestOutput(outputId: 'two');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: speaker,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final first = flow.speak('first');
        final second = flow.speak('second', output: other);
        await second.synthesisResult;
        await flow.pauseQueue();
        await Future.wait([flow.pauseSession(), flow.pauseSession()]);
        expect([speaker.pauseCount, other.pauseCount], [1, 1]);
        await expectLater(second.resumePlayback(), throwsStateError);
        final third = flow.speak('third');
        await first.stopPlayback();
        await flow.resumeSession();
        expect([speaker.resumeCount, other.resumeCount], [0, 1]);
        expect(flow.isQueuePaused, isTrue);
        expect(speaker.startedRequestKeys, [first.requestKey]);
        await flow.resumeQueue();
        expect(await third.synthesisResult, isA<TtsSynthesisCompletedResult>());
      },
    );

    test(
      'pause before first audio blocks delivery and stop cancels the hold',
      () async {
        final output = _PlaybackControllableTestOutput(outputId: 'speaker');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: output,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final request = flow.speak('held');
        await flow.pauseSession();
        await Future<void>.delayed(Duration.zero);
        expect(flow.isSessionPaused, isTrue);
        expect(flow.isQueuePaused, isFalse);
        expect(output.startedRequestKeys, isEmpty);
        final pending = flow.speak('queued');
        await flow.stopSession();
        expect(await request.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(await pending.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(request.hasActivePlayback, isFalse);
        expect(flow.isSessionPaused, isFalse);
        expect(
          await flow.speak('next').synthesisResult,
          isA<TtsSynthesisCompletedResult>(),
        );
      },
    );

    test(
      'stop supersedes a pending pause and queued resume across outputs',
      () async {
        final first = _PlaybackControllableTestOutput(outputId: 'first');
        final other = _PlaybackControllableTestOutput(outputId: 'other');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: first,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final one = flow.speak('one');
        final two = flow.speak('two', output: other);
        await two.synthesisResult;
        final queued = flow.speak('queued');
        final reply = first.pauseReply = Completer<void>();
        final pause = flow.pauseSession();
        expect(first.pauseCount, 1);
        final resume = flow.resumeSession();
        final stop = flow.stopSession();
        try {
          await Future.wait([
            pause,
            resume,
            stop,
          ]).timeout(const Duration(seconds: 2));
          expect([first.stopCount, other.stopCount], [1, 1]);
          expect(
            [first.resumeCount, other.resumeCount, other.pauseCount],
            [0, 0, 0],
          );
          expect(one.hasActivePlayback || two.hasActivePlayback, isFalse);
          expect(
            await queued.synthesisResult,
            isA<TtsSynthesisStoppedResult>(),
          );
          expect(flow.isSessionPaused, isFalse);
          final next = flow.speak('new');
          expect(
            await next.synthesisResult,
            isA<TtsSynthesisCompletedResult>(),
          );
          reply.completeError(StateError('late pause failure'));
          await Future<void>.delayed(Duration.zero);
          expect(next.hasActivePlayback, isTrue);
        } finally {
          if (!reply.isCompleted) reply.complete();
          await stop;
        }
      },
    );

    test(
      'failFast stops only the failed request after speaker sealed',
      () async {
        final speaker = _PlaybackControllableTestOutput(outputId: 'speaker');
        final tail = _PlaybackControllableTestOutput(outputId: 'tail');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: MulticastOutput(
            outputs: [speaker, tail],
            errorPolicy: MulticastOutputErrorPolicy.failFast,
          ),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final first = flow.speak('keep');
        await first.synthesisResult;
        tail.failFinish = true;
        final second = flow.speak('rollback');
        expect(await second.synthesisResult, isA<TtsSynthesisFailedResult>());
        expect(speaker.hasActivePlayback(second.requestKey), isFalse);
        expect(speaker.hasActivePlayback(first.requestKey), isTrue);
      },
    );

    test('bestEffort releases admission when only memory succeeds', () async {
      final speaker = _PlaybackControllableTestOutput(outputId: 'speaker')
        ..failFinish = true;
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
        defaultOutput: PrioritizedOutput(
          primary: MulticastOutput(
            outputs: [speaker, MemoryOutput()],
            errorPolicy: MulticastOutputErrorPolicy.bestEffort,
          ),
        ),
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 1,
          ),
        ),
      );
      await flow.init();
      addTearDown(flow.dispose);
      final first = flow.speak('copy');
      final second = flow.speak('next');
      expect(await first.synthesisResult, isA<TtsSynthesisCompletedResult>());
      expect(
        await second.synthesisResult.timeout(const Duration(seconds: 2)),
        isA<TtsSynthesisCompletedResult>(),
      );
    });

    test('memory-only wrappers preserve late chunks and admission', () async {
      final flow = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'memory',
          supportsStreaming: true,
          chunkCount: 2,
        ),
        defaultOutput: PrioritizedOutput(
          primary: MulticastOutput(outputs: [MemoryOutput()]),
        ),
        config: const TtsFlowConfig(
          synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
            maxOutstandingPlaybackRequests: 1,
          ),
        ),
      );
      await flow.init();
      addTearDown(flow.dispose);
      final first = flow.speak('first');
      final second = flow.speak('second');
      await first.synthesisResult;
      expect(await first.chunks.toList(), hasLength(2));
      expect(
        await second.synthesisResult.timeout(const Duration(seconds: 2)),
        isA<TtsSynthesisCompletedResult>(),
      );
    });

    test(
      'multicast synchronous completion preserves sibling admission',
      () async {
        final early = _PlaybackControllableTestOutput(
          outputId: 'early',
          completePlaybackWhenWriteStarts: true,
        );
        final other = _PlaybackControllableTestOutput(outputId: 'other');
        final mixed = MulticastOutput(
          outputs: [
            early,
            other,
            PrioritizedOutput(primary: MemoryOutput()),
          ],
        );
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: mixed,
          config: const TtsFlowConfig(
            synthesisAdmissionPolicy: TtsBoundedPlaybackBacklogPolicy(
              maxOutstandingPlaybackRequests: 1,
            ),
          ),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final first = flow.speak('first');
        final second = flow.speak('second');
        await first.synthesisResult;
        await Future<void>.delayed(Duration.zero);
        expect(other.startedRequestKeys, [first.requestKey]);
        expect(first.hasActivePlayback, isTrue);
        other.completePlayback(first.requestKey);
        await second.synthesisResult.timeout(const Duration(seconds: 2));
        expect(mixed.hasActivePlayback(first.requestKey), isFalse);
        await flow.stopSession();
        expect(early.stopCount, 0);
        expect(other.stopCount, 1);
      },
    );

    test(
      'failFast cancel drains every child and reports the first error',
      () async {
        final first = _PlaybackControllableTestOutput(outputId: 'first')
          ..failCancel = true;
        final second = _PlaybackControllableTestOutput(outputId: 'second')
          ..failCancel = true;
        final last = _PlaybackControllableTestOutput(outputId: 'last');
        final mixed = MulticastOutput(
          outputs: [first, second, last],
          errorPolicy: MulticastOutputErrorPolicy.failFast,
        );
        await mixed.init();
        addTearDown(mixed.dispose);
        const context = TtsOutputWriteContext(
          requestKey: 'abort',
          audioSpec: TtsAudioSpec.pcm(
            PcmDescriptor(sampleRateHz: 24000, bitsPerSample: 16, channels: 1),
          ),
          voice: null,
          options: null,
        );
        await mixed.startWrite(context);
        await expectLater(
          mixed.cancelWrite(
            SynthesisControl()..cancel(CancelReason.stopCurrent),
          ),
          throwsA(
            isA<TtsOutputFailure>().having(
              (e) => e.outputId,
              'outputId',
              'first',
            ),
          ),
        );
        expect(last.hasActivePlayback('abort'), isFalse);
        expect(second.hasActivePlayback('abort'), isFalse);
        expect(mixed.hasActivePlayback('abort'), isFalse);
        await mixed.startWrite(context);
        expect(await mixed.finishWrite(), isA<MulticastAudioArtifact>());
        await mixed.stopPlayback('abort');
      },
    );

    test(
      'single skip isolates failed child and preserves next request',
      () async {
        final first = _PlaybackControllableTestOutput(outputId: 'first');
        final middle = _PlaybackControllableTestOutput(outputId: 'middle')
          ..failStop = true;
        final last = _PlaybackControllableTestOutput(outputId: 'last');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: MulticastOutput(outputs: [first, middle, last]),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final one = flow.speak('skip');
        final two = flow.speak('keep');
        await two.synthesisResult;
        await expectLater(one.stopPlayback(), throwsStateError);
        expect(one.hasActivePlayback, isTrue);
        expect(last.hasActivePlayback(one.requestKey), isFalse);
        middle.failStop = false;
        await one.stopPlayback();
        expect(one.hasActivePlayback, isFalse);
        for (final player in [first, middle, last]) {
          expect(player.stopCount, 1);
          expect(player.hasActivePlayback(two.requestKey), isTrue);
        }
        await flow.stopSession();
      },
    );

    test(
      'failed pause holds admission but permits another pause attempt',
      () async {
        final speaker = _PlaybackControllableTestOutput(outputId: 'speaker');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: speaker,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final one = flow.speak('one');
        await one.synthesisResult;
        await Future<void>.delayed(Duration.zero);
        final started = flow.requestEvents.firstWhere(
          (event) => event.type == TtsRequestEventType.requestStarted,
        );
        final queued = flow.speak('held');
        final reply = speaker.pauseReply = Completer<void>();
        final pause = flow.pauseSession();
        reply.completeError(StateError('Device refused pause'));
        await expectLater(pause, throwsStateError);
        expect(flow.isSessionPaused, isTrue);
        expect((await started).requestKey, queued.requestKey);
        await Future<void>.delayed(Duration.zero);
        speaker.pauseReply = null;
        await flow.pauseSession();
        await flow.pauseSession();
        expect(speaker.pauseCount, 2);
        expect(speaker.startedRequestKeys, [one.requestKey]);
        await flow.resumeSession();
        expect(
          await queued.synthesisResult.timeout(const Duration(seconds: 2)),
          isA<TtsSynthesisCompletedResult>(),
        );
        await flow.stopSession();
      },
    );

    for (final terminal in [false, true]) {
      test('multicast control during admission, terminal=$terminal', () async {
        final first = _PlaybackControllableTestOutput(outputId: 'first');
        final waiting = _OpeningSpeaker();
        final group = MulticastOutput(outputs: [first, waiting]);
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: PrioritizedOutput(primary: group),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final request = flow.speak('mixed');
        await waiting.opening.future;
        final gate = first.pauseReply = Completer<void>();
        try {
          var paused = false;
          final pause = flow.pauseSession().then((_) => paused = true);
          await Future<void>.delayed(Duration.zero);
          expect(first.pauseCount, 1);
          if (terminal) {
            first.completePlayback(request.requestKey);
            await Future<void>.delayed(Duration.zero);
            // 终态通知仍需等所有分支完成注册，但不能因此继续等设备控制。
            expect(paused, isTrue);
            expect(group.hasActivePlayback(request.requestKey), isFalse);
          } else {
            gate.complete();
          }
          await pause;
          waiting.rejectResume = !terminal;
          if (!terminal) {
            await expectLater(flow.resumeSession(), throwsStateError);
            expect(first.resumeCount, 1);
            expect(flow.isSessionPaused, isTrue);
            waiting.rejectResume = false;
          }
          await flow.resumeSession();
          expect(flow.isSessionPaused, isFalse);
          expect(waiting.resumed, terminal ? 1 : 2);
          expect(first.resumeCount, terminal ? 0 : 2);
        } finally {
          if (!gate.isCompleted) gate.complete();
          waiting.release.complete();
        }
        expect(
          await request.synthesisResult,
          isA<TtsSynthesisCompletedResult>(),
        );
        expect(request.hasActivePlayback, isTrue);
        await flow.stopSession();
        expect(waiting.stopCount, 1);
      });
    }

    test('session stop interrupts multicast resume during admission', () async {
      final first = _PlaybackControllableTestOutput(outputId: 'first');
      final waiting = _OpeningSpeaker();
      final reply = waiting.resumeReply = Completer<void>();
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
        defaultOutput: MulticastOutput(outputs: [first, waiting]),
      );
      await flow.init();
      addTearDown(flow.dispose);
      final request = flow.speak('mixed');
      await waiting.opening.future;
      await flow.pauseSession();
      final resume = flow.resumeSession();
      await waiting.resuming.future;
      try {
        expect(first.resumeCount, 1);
        await flow.stopSession();
        await resume;
        expect(await request.synthesisResult, isA<TtsSynthesisStoppedResult>());
        expect(request.hasActivePlayback, isFalse);
        expect(flow.isSessionPaused, isFalse);
        final fresh = flow.speak('new', output: first);
        expect(await fresh.synthesisResult, isA<TtsSynthesisCompletedResult>());
        reply.completeError(StateError('Stale device reply'));
        await Future<void>.delayed(Duration.zero);
        expect(fresh.hasActivePlayback, isTrue);
        await flow.stopSession();
      } finally {
        if (!reply.isCompleted) reply.complete();
        waiting.release.complete();
      }
    });

    test(
      'multicast pauses healthy sibling despite another device error',
      () async {
        final first = _PlaybackControllableTestOutput(outputId: 'first');
        final last = _PlaybackControllableTestOutput(outputId: 'last');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: MulticastOutput(outputs: [first, last]),
        );
        await flow.init();
        addTearDown(flow.dispose);
        await flow.speak('mixed').synthesisResult;
        final reply = first.pauseReply = Completer<void>();
        final pause = flow.pauseSession();
        reply.completeError(StateError('Pause failed'));
        await expectLater(pause, throwsStateError);
        expect(last.pauseCount, 1);
        await flow.stopSession();
      },
    );

    for (final multicast in [false, true]) {
      test('terminal releases pending pause, multicast=$multicast', () async {
        final early = _PlaybackControllableTestOutput(outputId: 'early');
        final active = _PlaybackControllableTestOutput(outputId: 'active');
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: multicast
              ? MulticastOutput(outputs: [early, active])
              : early,
        );
        await flow.init();
        addTearDown(flow.dispose);
        final one = flow.speak('mixed');
        await one.synthesisResult;
        if (!multicast) {
          await flow.speak('second', output: active).synthesisResult;
        }
        final reply = early.pauseReply = Completer<void>();
        final healthyReply = active.pauseReply = Completer<void>();
        var acknowledged = false;
        final pause = flow.pauseSession().then((_) {
          acknowledged = true;
        });
        try {
          if (multicast) expect(active.pauseCount, 1);
          early.completePlayback(one.requestKey);
          await Future<void>.delayed(Duration.zero);
          expect(active.pauseCount, 1);
          expect(acknowledged, isFalse);
          healthyReply.complete();
          await pause.timeout(const Duration(seconds: 2));
          await flow.resumeSession();
          reply.completeError(StateError('Playback already finished'));
          await Future<void>.delayed(Duration.zero);
          expect([early.resumeCount, active.resumeCount], [0, 1]);
          await flow.stopSession();
        } finally {
          if (!reply.isCompleted) reply.complete();
          if (!healthyReply.isCompleted) healthyReply.complete();
        }
      });
    }

    test('mixed session stop retries only failed children', () async {
      final shared = _SessionSpeaker(outputId: 'shared');
      final ordinary = _PlaybackControllableTestOutput(outputId: 'other')
        ..failStop = true;
      final mixed = MulticastOutput(outputs: [ordinary, shared]);
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
        defaultOutput: PrioritizedOutput(primary: mixed),
      );
      await flow.init();
      addTearDown(flow.dispose);
      final first = flow.speak('one');
      final second = flow.speak('two');
      await second.synthesisResult;
      await expectLater(flow.stopSession(), throwsStateError);
      expect(flow.isSessionPaused, isTrue);
      expect(shared.batchStops, 1);
      expect(shared.stopCount, 0);
      expect(first.hasActivePlayback && second.hasActivePlayback, isTrue);
      ordinary.failStop = false;
      await flow.stopSession();
      expect(shared.batchStops, 1);
      expect(ordinary.stopCount, 2);
      expect(first.hasActivePlayback || second.hasActivePlayback, isFalse);
      expect(flow.isSessionPaused, isFalse);
    });

    test(
      'mixed session stop retains a sibling after one child completes',
      () async {
        final shared = _SessionSpeaker(outputId: 'shared');
        final other = _PlaybackControllableTestOutput(outputId: 'other');
        final mixed = MulticastOutput(outputs: [shared, other]);
        final flow = TtsFlow(
          engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
          defaultOutput: PrioritizedOutput(primary: mixed),
        );
        await flow.init();
        addTearDown(flow.dispose);
        final request = flow.speak('one');
        await request.synthesisResult;
        other.completePlayback(request.requestKey);
        await Future<void>.delayed(Duration.zero);
        expect(request.hasActivePlayback, isTrue);
        await flow.stopSession();
        expect(shared.batchStops, 1);
        expect(other.stopCount, 0);
        expect(mixed.hasActivePlayback(request.requestKey), isFalse);
      },
    );

    for (final session in [true, false]) {
      test(
        'stop errors after release free multicast slots (session=$session)',
        () async {
          final speaker = _PlaybackControllableTestOutput(outputId: 'speaker')
            ..failAfterStop = true;
          final output = PrioritizedOutput(
            primary: MulticastOutput(outputs: [speaker]),
          );
          final flow = TtsFlow(
            engine: SineTtsEngine(
              engineId: 'released',
              supportsStreaming: true,
            ),
            defaultOutput: output,
          );
          await flow.init();
          addTearDown(flow.dispose);
          final stopped = <String>[];
          final sub = flow.requestEvents
              .where(
                (e) => e.type == TtsRequestEventType.requestPlaybackStopped,
              )
              .listen((e) => stopped.add(e.requestKey));
          addTearDown(sub.cancel);
          final first = flow.speak('one');
          await first.synthesisResult;
          await expectLater(
            session ? flow.stopSession() : first.stopPlayback(),
            throwsStateError,
          );
          expect(speaker.hasActivePlayback(first.requestKey), isFalse);
          expect(first.hasActivePlayback, isFalse);
          speaker.failAfterStop = false;
          if (session) await flow.stopSession();
          final second = flow.speak('two');
          final third = flow.speak('three');
          await second.synthesisResult;
          await Future<void>.delayed(Duration.zero);
          expect(third.hasActivePlayback, isTrue);
          expect(stopped, [first.requestKey]);
          expect(speaker.stopCount, 1);
        },
      );
    }

    test('stop failure isolates outputs and allows a retry', () async {
      final first = _PlaybackControllableTestOutput(outputId: 'first');
      final other = _PlaybackControllableTestOutput(outputId: 'other')
        ..failStop = true;
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
        defaultOutput: first,
      );
      await flow.init();
      addTearDown(flow.dispose);
      final one = flow.speak('one');
      final two = flow.speak('two', output: other);
      await two.synthesisResult;
      await expectLater(flow.stopSession(), throwsStateError);
      expect(one.hasActivePlayback, isFalse);
      expect(two.hasActivePlayback, isTrue);
      expect(flow.isSessionPaused, isTrue);
      other.failStop = false;
      await flow.stopSession();
      expect(two.hasActivePlayback, isFalse);
      expect(first.stopCount, 1);
      expect(flow.isSessionPaused, isFalse);
    });

    test('dispose wakes a request held before opening its output', () async {
      final output = _PlaybackControllableTestOutput(outputId: 'speaker');
      final flow = TtsFlow(
        engine: SineTtsEngine(engineId: 'session', supportsStreaming: true),
        defaultOutput: output,
      );
      await flow.init();
      final request = flow.speak('held');
      await flow.pauseSession();
      await Future<void>.delayed(Duration.zero);
      await flow.dispose();
      final result = await request.synthesisResult as TtsSynthesisStoppedResult;
      expect(result.reason, TtsSynthesisStopReason.serviceDisposed);
      expect(output.startedRequestKeys, isEmpty);
      expect(flow.isSessionPaused, isFalse);
    });

    test(
      'physical playback controls are separate from synthesis controls',
      () async {
        final output = _PlaybackControllableTestOutput(outputId: 'speaker');
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 1,
          ),
          defaultOutput: output,
        );
        final events = <TtsRequestEvent>[];
        final sub = service.requestEvents.listen(events.add);

        await service.init();
        final request = service.speak('hello', utteranceId: 'playback-control');
        await request.chunks.drain();

        expect(request.hasActivePlayback, isTrue);
        await request.pausePlayback();
        await request.resumePlayback();
        await request.stopPlayback();
        await Future<void>.delayed(Duration.zero);

        expect(output.pauseCount, 1);
        expect(output.resumeCount, 1);
        expect(output.stopCount, 1);
        expect(request.hasActivePlayback, isFalse);
        expect(
          events.map((event) => event.type),
          containsAll(<TtsRequestEventType>[
            TtsRequestEventType.requestPlaybackPaused,
            TtsRequestEventType.requestPlaybackResumed,
            TtsRequestEventType.requestPlaybackStopped,
          ]),
        );

        await sub.cancel();
        await service.dispose();
      },
    );

    test(
      'speak with output override routes audio only to override output',
      () async {
        final defaultOutput = _TrackingOutput(outputId: 'default');
        final overrideOutput = _TrackingOutput(outputId: 'override');
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 3,
            chunkDelay: const Duration(milliseconds: 2),
          ),
          defaultOutput: defaultOutput,
        );

        await service.init();

        final chunks = await service
            .speak(
              'override output test',
              utteranceId: 'override-1',
              output: overrideOutput,
            )
            .chunks
            .toList();

        expect(chunks, isNotEmpty);
        expect(overrideOutput.consumedChunks, isNotEmpty);
        expect(defaultOutput.consumedChunks, isEmpty);

        await service.dispose();
      },
    );

    test(
      'engine shutdown failure still releases a failing output once',
      () async {
        final failure = StateError('engine shutdown');
        final output = _LifecycleTrackingOutput(
          outputId: 'shutdown',
          disposeError: StateError('output shutdown'),
        );
        final service = TtsFlow(
          engine: _ChunkSpecEngine(
            negotiatedCapabilities: {PcmCapability.wav()},
            emittedSpec: const TtsAudioSpec.mp3(),
            disposeError: failure,
          ),
          defaultOutput: output,
        );
        await service.init();
        final done = service.requestEvents.drain<void>();
        await expectLater(service.dispose(), throwsA(same(failure)));
        await service.dispose();
        expect(output.disposeCount, 1);
        await done;
      },
    );

    test('flow initializes and disposes request-level outputs', () async {
      final defaultOutput = _LifecycleTrackingOutput(outputId: 'default');
      final overrideOutput = _LifecycleTrackingOutput(outputId: 'override');
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 1,
        ),
        defaultOutput: defaultOutput,
      );

      await service.init();
      expect(defaultOutput.initCount, 1);
      expect(overrideOutput.initCount, 0);

      await service
          .speak(
            'hello',
            utteranceId: 'override-lifecycle',
            output: overrideOutput,
          )
          .chunks
          .drain();

      expect(overrideOutput.initCount, 1);
      expect(overrideOutput.startWriteCount, 1);
      expect(defaultOutput.startWriteCount, 0);

      await service.dispose();

      expect(defaultOutput.disposeCount, 1);
      expect(overrideOutput.disposeCount, 1);
    });

    test('flow initializes a reused output only once', () async {
      final output = _LifecycleTrackingOutput(outputId: 'reused');
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 1,
        ),
      );

      await service.init();
      await service
          .speak('first', utteranceId: 'reused-1', output: output)
          .chunks
          .drain();
      await service
          .speak('second', utteranceId: 'reused-2', output: output)
          .chunks
          .drain();

      expect(output.initCount, 1);
      expect(output.startWriteCount, 2);

      await service.dispose();
      expect(output.disposeCount, 1);
    });

    test(
      'request-level output initialization failure follows queue policy',
      () async {
        final failingOutput = _LifecycleTrackingOutput(
          outputId: 'failing',
          throwOnInit: true,
        );
        final succeedingOutput = _LifecycleTrackingOutput(
          outputId: 'succeeding',
        );
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 1,
          ),
          config: const TtsFlowConfig(
            queueFailurePolicy: TtsQueueFailurePolicy.continueOnError,
          ),
        );

        await service.init();

        await expectLater(
          service
              .speak('first', utteranceId: 'init-fails', output: failingOutput)
              .chunks
              .drain(),
          throwsA(isA<TtsError>()),
        );
        await service
            .speak(
              'second',
              utteranceId: 'init-succeeds',
              output: succeedingOutput,
            )
            .chunks
            .drain();

        expect(failingOutput.initCount, 1);
        expect(succeedingOutput.startWriteCount, 1);

        await service.dispose();
        expect(failingOutput.disposeCount, 1);
        expect(succeedingOutput.disposeCount, 1);
      },
    );

    test('no default output and no override fails request', () async {
      final service = TtsFlow(
        engine: SineTtsEngine(
          engineId: 'fake-engine',
          supportsStreaming: true,
          chunkCount: 2,
          chunkDelay: const Duration(milliseconds: 2),
        ),
      );

      await service.init();

      expect(
        () => service.speak('missing output', utteranceId: 'no-output'),
        throwsA(
          isA<TtsError>()
              .having(
                (error) => error.code,
                'code',
                TtsErrorCode.invalidRequest,
              )
              .having((error) => error.requestKey, 'requestKey', isNotEmpty),
        ),
      );

      await service.dispose();
    });

    test(
      'no default output with per-request override works normally',
      () async {
        final overrideOutput = _TrackingOutput(outputId: 'override');
        final service = TtsFlow(
          engine: SineTtsEngine(
            engineId: 'fake-engine',
            supportsStreaming: true,
            chunkCount: 3,
            chunkDelay: const Duration(milliseconds: 2),
          ),
        );

        await service.init();

        final chunks = await service
            .speak(
              'no default, use override',
              utteranceId: 'no-default-override',
              output: overrideOutput,
            )
            .chunks
            .toList();

        expect(chunks, isNotEmpty);
        expect(overrideOutput.consumedChunks, isNotEmpty);

        await service.dispose();
      },
    );
  });
}

final class _AlwaysFailOutput implements TtsOutput {
  _AlwaysFailOutput({required this.outputId});

  @override
  final String outputId;

  @override
  Set<AudioCapability> get inAudioCapabilities => {PcmCapability.wav()};

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {}

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    throw const TtsError(
      code: TtsErrorCode.outputWriteFailed,
      message: 'Injected output failure.',
    );
  }

  @override
  Future<AudioArtifact> finishWrite() async {
    throw const TtsError(
      code: TtsErrorCode.outputWriteFailed,
      message: 'Injected output failure.',
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {}

  @override
  Future<void> dispose() async {}
}

final class _FailFirstOutput implements TtsOutput {
  _FailFirstOutput({required this.outputId, required int remainingFailures})
    : _remainingFailures = remainingFailures;

  @override
  final String outputId;

  int _remainingFailures;
  TtsOutputWriteContext? _session;

  @override
  Set<AudioCapability> get inAudioCapabilities => {PcmCapability.wav()};

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    _session = session;
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    final session = _session;
    if (session == null) {
      return;
    }
    if (_remainingFailures > 0) {
      _remainingFailures--;
      throw const TtsError(
        code: TtsErrorCode.outputWriteFailed,
        message: 'Injected request-specific failure.',
      );
    }
  }

  @override
  Future<AudioArtifact> finishWrite() async {
    final session = _session;
    if (session == null) {
      throw StateError('No active output session.');
    }
    return InMemoryAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      audioBytes: Uint8List(0),
      totalBytes: 0,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {}

  @override
  Future<void> dispose() async {
    _session = null;
  }
}

final class _CaptureCancelOutput implements TtsOutput {
  Future<void> Function()? onFinish;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  TtsOutputWriteContext? _session;
  CancelReason? lastCancelReason;

  @override
  String get outputId => 'capture-cancel-output';

  @override
  Set<AudioCapability> get inAudioCapabilities => {
    PcmCapability.wav(),
    const Mp3Capability(),
  };

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    _session = session;
    _buffer.clear();
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    if (chunk is! TtsAudioChunk) {
      return;
    }

    _buffer.add(chunk.bytes);
  }

  @override
  Future<AudioArtifact> finishWrite() async {
    await onFinish?.call();
    final session = _session;
    if (session == null) {
      throw StateError('No active output session.');
    }
    final bytes = _buffer.takeBytes();
    _session = null;
    return InMemoryAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      audioBytes: bytes,
      totalBytes: bytes.length,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    lastCancelReason = control.cancelReason;
    _session = null;
    _buffer.clear();
  }

  @override
  Future<void> dispose() async {
    _session = null;
    _buffer.clear();
  }
}

final class _PcmOnlyOutput implements TtsOutput {
  _PcmOnlyOutput({required this.outputId, required Set<int> sampleRatesHz})
    : _sampleRatesHz = Set<int>.from(sampleRatesHz);

  @override
  final String outputId;

  final Set<int> _sampleRatesHz;
  TtsOutputWriteContext? _session;

  @override
  Set<AudioCapability> get inAudioCapabilities => {
    PcmCapability(
      sampleRatesHz: _sampleRatesHz,
      bitsPerSample: const {16},
      channels: const {1},
      encodings: const {PcmEncoding.signedInt},
    ),
  };

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    _session = session;
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {}

  @override
  Future<AudioArtifact> finishWrite() async {
    final session = _session;
    if (session == null) {
      throw StateError('No active output session.');
    }
    return InMemoryAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      audioBytes: Uint8List(0),
      totalBytes: 0,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    _session = null;
  }

  @override
  Future<void> dispose() async {
    _session = null;
  }
}

final class _TrackingOutput implements TtsOutput {
  _TrackingOutput({required this.outputId});

  @override
  final String outputId;

  final List<TtsChunk> consumedChunks = [];
  TtsOutputWriteContext? _session;
  TtsAudioSpec? lastInitAudioSpec;

  @override
  Set<AudioCapability> get inAudioCapabilities => {
    PcmCapability.wav(),
    const Mp3Capability(),
  };

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    _session = session;
    lastInitAudioSpec = session.audioSpec;
    consumedChunks.clear();
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    consumedChunks.add(chunk);
  }

  @override
  Future<AudioArtifact> finishWrite() async {
    final session = _session;
    if (session == null) throw StateError('No active session.');
    return InMemoryAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      audioBytes: Uint8List(0),
      totalBytes: 0,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    _session = null;
  }

  @override
  Future<void> dispose() async {
    _session = null;
    lastInitAudioSpec = null;
  }
}

final class _LifecycleTrackingOutput implements TtsOutput {
  _LifecycleTrackingOutput({
    required this.outputId,
    this.throwOnInit = false,
    this.disposeError,
  });
  final Object? disposeError;

  @override
  final String outputId;

  final bool throwOnInit;

  var initCount = 0;
  var startWriteCount = 0;
  var disposeCount = 0;
  var overlappingSessionAttempted = false;
  final lifecycle = <String>[];
  var _initialized = false;
  TtsOutputWriteContext? _session;

  @override
  Set<AudioCapability> get inAudioCapabilities => {PcmCapability.wav()};

  @override
  Future<void> init() async {
    initCount++;
    if (throwOnInit) {
      throw StateError('Injected initialization failure.');
    }
    _initialized = true;
  }

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    if (!_initialized) {
      throw StateError('Output was not initialized.');
    }
    if (_session != null) {
      overlappingSessionAttempted = true;
      throw StateError('Previous output session is still active.');
    }
    startWriteCount++;
    _session = session;
    lifecycle.add('init:${session.requestKey}');
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {}

  @override
  Future<AudioArtifact> finishWrite() async {
    final session = _session;
    if (session == null) {
      throw StateError('No active output session.');
    }
    _session = null;
    lifecycle.add('finalize:${session.requestKey}');
    return InMemoryAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      audioBytes: Uint8List(0),
      totalBytes: 0,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    final requestKey = _session?.requestKey;
    _session = null;
    if (requestKey != null) {
      lifecycle.add('cancel:$requestKey');
    }
  }

  @override
  Future<void> dispose() async {
    disposeCount++;
    _session = null;
    if (disposeError != null) throw disposeError!;
  }
}

final class _ChunkSpecEngine with TtsEngineDefaults implements TtsEngine {
  _ChunkSpecEngine({
    required Set<AudioCapability> negotiatedCapabilities,
    required this.emittedSpec,
    this.disposeError,
    this.beforeAudio,
    this.maxInputCharacterCount = 0,
  }) : _negotiatedCapabilities = Set<AudioCapability>.from(
         negotiatedCapabilities,
       );

  final Set<AudioCapability> _negotiatedCapabilities;
  final TtsAudioSpec emittedSpec;
  final void Function(TtsRequest)? beforeAudio;
  final Object? disposeError;

  @override
  String get engineId => 'chunk-spec-engine';

  @override
  final int maxInputCharacterCount;

  @override
  bool get supportsStreaming => true;

  @override
  Set<AudioCapability> get outAudioCapabilities => _negotiatedCapabilities;

  @override
  Future<List<TtsVoice>> getAvailableVoices({String? locale}) async {
    return const [TtsVoice(voiceId: 'default', isDefault: true)];
  }

  @override
  Future<TtsVoice> getDefaultVoice() async {
    return const TtsVoice(voiceId: 'default', isDefault: true);
  }

  @override
  Future<TtsVoice> getDefaultVoiceForLocale(String locale) async {
    return const TtsVoice(voiceId: 'default', isDefault: true);
  }

  @override
  Future<void> init() async {}

  @override
  Stream<TtsChunk> synthesize(
    TtsRequest request,
    SynthesisControl control,
    TtsAudioSpec resolvedFormat,
  ) async* {
    beforeAudio?.call(request);
    yield TtsAudioChunk(
      requestKey: request.requestKey,
      sequenceNumber: 0,
      bytes: Uint8List.fromList(<int>[1, 2, 3]),
      audioSpec: emittedSpec,
      isLastChunk: true,
      timestamp: DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> dispose() async {
    if (disposeError != null) throw disposeError!;
  }
}

final class _PlaybackAwareTestOutput
    implements TtsOutput, PlaybackAwareOutput, PlaybackFailureAwareOutput {
  _PlaybackAwareTestOutput({
    required this.outputId,
    required this.playbackCompletionDelay,
    this.playbackFailureDelay,
  });

  @override
  final String outputId;

  final Duration? playbackCompletionDelay;
  final Duration? playbackFailureDelay;
  final StreamController<TtsOutputPlaybackCompletedEvent>
  _playbackCompletedController =
      StreamController<TtsOutputPlaybackCompletedEvent>.broadcast();
  final StreamController<TtsOutputPlaybackFailedEvent>
  _playbackFailedController =
      StreamController<TtsOutputPlaybackFailedEvent>.broadcast();

  TtsOutputWriteContext? _session;
  String? _playbackId;
  int _bytesCount = 0;

  @override
  Set<AudioCapability> get inAudioCapabilities => {
    PcmCapability.wav(),
    const Mp3Capability(),
  };

  @override
  Stream<TtsOutputPlaybackCompletedEvent> get playbackCompletedEvents =>
      _playbackCompletedController.stream;

  @override
  Stream<TtsOutputPlaybackFailedEvent> get playbackFailedEvents =>
      _playbackFailedController.stream;

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    _session = session;
    _playbackId = 'playback-${session.requestKey}';
    _bytesCount = 0;
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {
    if (chunk is! TtsAudioChunk) {
      return;
    }
    _bytesCount += chunk.bytes.length;
  }

  @override
  Future<AudioArtifact> finishWrite() async {
    final session = _session;
    final playbackId = _playbackId;
    if (session == null || playbackId == null) {
      throw StateError('No active session.');
    }

    final completionDelay = playbackCompletionDelay;
    if (completionDelay != null) {
      Future<void>.delayed(completionDelay, () {
        if (_playbackCompletedController.isClosed) {
          return;
        }
        _playbackCompletedController.add(
          TtsOutputPlaybackCompletedEvent(
            requestKey: session.requestKey,
            outputId: outputId,
            playbackId: playbackId,
            playedDuration: Duration(milliseconds: _bytesCount),
          ),
        );
      });
    }
    final failureDelay = playbackFailureDelay;
    if (failureDelay != null) {
      Future<void>.delayed(failureDelay, () {
        if (_playbackFailedController.isClosed) {
          return;
        }
        _playbackFailedController.add(
          TtsOutputPlaybackFailedEvent(
            requestKey: session.requestKey,
            outputId: outputId,
            playbackId: playbackId,
            error: TtsError(
              code: TtsErrorCode.outputPlaybackFailed,
              message: 'Playback failed in test output.',
              requestKey: session.requestKey,
            ),
          ),
        );
      });
    }

    _session = null;
    _playbackId = null;
    return PlaybackAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      playbackId: playbackId,
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    _session = null;
    _playbackId = null;
  }

  @override
  Future<void> dispose() async {
    _session = null;
    _playbackId = null;
    await _playbackCompletedController.close();
    await _playbackFailedController.close();
  }
}

final class _PlaybackControllableTestOutput
    implements TtsOutput, PlaybackControllableOutput {
  _PlaybackControllableTestOutput({
    required this.outputId,
    this.completePlaybackWhenWriteStarts = false,
  }) : _completed = StreamController<TtsOutputPlaybackCompletedEvent>.broadcast(
         sync: completePlaybackWhenWriteStarts,
       ),
       _failed = StreamController<TtsOutputPlaybackFailedEvent>.broadcast(
         sync: completePlaybackWhenWriteStarts,
       );

  @override
  final String outputId;

  final bool completePlaybackWhenWriteStarts;

  final StreamController<TtsOutputPlaybackCompletedEvent> _completed;
  final StreamController<TtsOutputPlaybackFailedEvent> _failed;
  final Set<String> _activeRequestKeys = <String>{};
  final List<String> startedRequestKeys = <String>[];
  bool failStop = false;
  bool failAfterStop = false;
  bool failFinish = false;
  bool failCancel = false;
  Completer<void>? pauseReply;
  TtsOutputWriteContext? _session;
  var pauseCount = 0;
  var resumeCount = 0;
  var stopCount = 0;

  @override
  Set<AudioCapability> get inAudioCapabilities => {PcmCapability.wav()};

  @override
  Stream<TtsOutputPlaybackCompletedEvent> get playbackCompletedEvents =>
      _completed.stream;

  @override
  Stream<TtsOutputPlaybackFailedEvent> get playbackFailedEvents =>
      _failed.stream;

  @override
  Future<void> init() async {}

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    _session = session;
    _activeRequestKeys.add(session.requestKey);
    startedRequestKeys.add(session.requestKey);
    if (completePlaybackWhenWriteStarts) {
      completePlayback(session.requestKey);
    }
  }

  @override
  Future<void> writeChunk(TtsChunk chunk) async {}

  @override
  Future<AudioArtifact> finishWrite() async {
    if (failFinish) throw StateError('Seal failed.');
    final session = _session;
    if (session == null) {
      throw StateError('No active output session.');
    }
    _session = null;
    return PlaybackAudioArtifact(
      requestKey: session.requestKey,
      audioSpec: session.audioSpec,
      playbackId: 'playback-${session.requestKey}',
    );
  }

  @override
  Future<void> cancelWrite(SynthesisControl control) async {
    final requestKey = _session?.requestKey;
    if (requestKey != null) {
      _activeRequestKeys.remove(requestKey);
    }
    _session = null;
    if (failCancel) throw StateError('Device failed to cancel.');
  }

  @override
  bool hasActivePlayback(String requestKey) =>
      _activeRequestKeys.contains(requestKey);

  @override
  Future<void> pausePlayback(String requestKey) async {
    if (!hasActivePlayback(requestKey)) {
      throw StateError('No active playback.');
    }
    pauseCount++;
    await pauseReply?.future;
  }

  @override
  Future<void> resumePlayback(String requestKey) async {
    if (!hasActivePlayback(requestKey)) {
      throw StateError('No active playback.');
    }
    resumeCount++;
  }

  @override
  Future<void> stopPlayback(String requestKey) async {
    if (!hasActivePlayback(requestKey)) {
      throw StateError('No active playback.');
    }
    if (failStop) throw StateError('Device failed to stop.');
    stopCount++;
    _activeRequestKeys.remove(requestKey);
    if (failAfterStop) throw StateError('Cleanup failed after stop.');
  }

  void completePlayback(String requestKey) {
    if (!_activeRequestKeys.remove(requestKey)) {
      throw StateError('No active playback.');
    }
    _completed.add(
      TtsOutputPlaybackCompletedEvent(
        requestKey: requestKey,
        outputId: outputId,
        playbackId: 'playback-$requestKey',
      ),
    );
  }

  @override
  Future<void> dispose() async {
    _activeRequestKeys.clear();
    await _completed.close();
    await _failed.close();
  }
}

final class _ShortPcmSpeaker extends _PlaybackControllableTestOutput
    implements TtsPcmPrefetchOutput {
  _ShortPcmSpeaker() : super(outputId: 'pcm');
  @override
  bool canPrefetchPcm(TtsAudioSpec next) => next.pcm != null;
}

final class _OpeningSpeaker extends _PlaybackControllableTestOutput
    implements PendingPlaybackResume {
  _OpeningSpeaker() : super(outputId: 'opening');
  final resuming = Completer<void>();
  Completer<void>? resumeReply;
  final opening = Completer<void>();
  final release = Completer<void>();
  bool rejectResume = false;
  int resumed = 0;

  @override
  Future<void> startWrite(TtsOutputWriteContext session) async {
    opening.complete();
    await Future.any<void>([release.future, session.control!.whenCanceled]);
    if (session.control!.isCanceled) throw StateError('Opening cancelled');
    await super.startWrite(session);
  }

  @override
  Future<void> resumePendingPlayback(String requestKey) async {
    resumed++;
    if (!resuming.isCompleted) resuming.complete();
    if (rejectResume) throw StateError('Pending resume rejected');
    await resumeReply?.future;
  }
}

final class _SessionSpeaker extends _PlaybackControllableTestOutput
    implements PlaybackSessionStop {
  _SessionSpeaker({required super.outputId});
  int batchStops = 0;
  @override
  Future<void> stopAllPlayback() async {
    batchStops++;
    _activeRequestKeys.clear();
  }
}

final class _ToggleSynthesisAdmissionPolicy
    implements TtsSynthesisAdmissionPolicy {
  _ToggleSynthesisAdmissionPolicy({required this.isOpen});

  bool isOpen;
  TtsSynthesisAdmissionSnapshot? lastSnapshot;

  @override
  bool allowsNextSynthesis(TtsSynthesisAdmissionSnapshot snapshot) {
    lastSnapshot = snapshot;
    return isOpen;
  }
}
