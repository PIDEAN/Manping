#!/usr/bin/env python3
"""Regress diagnostic failure propagation and portable/private output."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import network_stability_check as network
from diagnostic_privacy import BUILD, portable, scrub
from memory_check import extended_idle_released
from media_isolation_check import playback_events_passed
from performance_check import navigation_complete, run_app
from scroll_fps_check import resource_summary
from diagnostic_terminal import terminal_outcome
from verify_shader_runtime import render_failures


class DiagnosticChecks(unittest.TestCase):
    def test_playback_events_require_each_success_once_without_assuming_order(self):
        scenarios = ['queued seek', 'load IDs', 'optional retirement', 'optional render wakeup',
                     'current readback', 'paused startup FBO', 'startup redraw strict flags', 'offscreen FBO']
        lines = [f'PASS {name}, checked' for name in scenarios]
        self.assertTrue(playback_events_passed(0, '\n'.join(lines)))
        self.assertTrue(playback_events_passed(0, '\n'.join(reversed(lines)) + '\n'))
        self.assertFalse(playback_events_passed(1, '\n'.join(lines)))
        for index in range(len(lines)):
            rest = lines[:index] + lines[index + 1:]
            for tail in ([], [rest[0]], ['FAIL ' + scenarios[index] + ', stopped'],
                         ['PASS ' + scenarios[index]], ['PASS unrecognized, checked']):
                self.assertFalse(playback_events_passed(0, '\n'.join(rest + tail)))

    def test_extended_idle_requires_one_final_census_after_ack_before_end(self):
        idle = 'PERF memory_stress IDLE iteration=150 wait_ack=idle.resume timeout_s=90 engine=closed'
        ack = 'PERF memory_stress ACK iteration=150 phase=idle engine=closed'
        census = ('PERF lifetime iteration=150 retained_old_players=0 retained_surfaces=0 retained_video_layers=0 '
                  'current_engine=closed pool_reuses=149 retained_layer_references=0 first_retained_open=0')
        final = census + ' phase=post_idle_ack records=150'
        end = 'PERF memory_stress END player_open_close=150 actual_engines=150'
        valid = '\n'.join([census, idle, ack, final, end])
        self.assertTrue(extended_idle_released(valid, 150, 95))
        for seconds in (None, 94.999, float('nan'), float('inf')):
            self.assertFalse(extended_idle_released(valid, 150, seconds))
        for events in ([idle, ack, end], [idle, final, ack, end], [idle, ack, end, final],
                       [idle, ack, census, end], [idle, ack, final, final, end], [idle, final, end],
                       [ack, final, end], [idle, ack, final],
                       [idle, ack, final.replace('iteration=150', 'iteration=125'), end]):
            with self.subTest(events=events):
                self.assertFalse(extended_idle_released('\n'.join([census, *events]), 150, 100))

    def test_extended_idle_checks_live_objects_separately_from_layer_references(self):
        valid = '\n'.join([
            'PERF memory_stress IDLE iteration=150 wait_ack=idle.resume timeout_s=90 engine=closed',
            'PERF memory_stress ACK iteration=150 phase=idle engine=closed',
            'PERF lifetime iteration=150 retained_old_players=0 retained_surfaces=0 retained_video_layers=1 '
            'current_engine=closed pool_reuses=149 retained_layer_references=150 first_retained_open=0 '
            'phase=post_idle_ack records=150',
            'PERF memory_stress END player_open_close=150 actual_engines=150'])
        self.assertTrue(extended_idle_released(valid, 150, 100))
        for field, value in [('retained_old_players', '2'), ('retained_surfaces', '1'), ('current_engine', 'active'),
                             ('first_retained_open', '55'), ('records', '0'), ('retained_video_layers', '0'),
                             ('retained_video_layers', '2'),
                             ('retained_layer_references', '0'), ('retained_layer_references', '151')]:
            with self.subTest(field=field, value=value):
                original = next(token for token in valid.split() if token.startswith(field + '='))
                self.assertFalse(extended_idle_released(valid.replace(original, f'{field}={value}'), 150, 100))
                self.assertFalse(extended_idle_released(valid.replace(original, ''), 150, 100))

    def test_audio_fault_requires_separate_audio_and_no_video_failover(self):
        with patch.object(network, 'FaultOrigins') as origin:
            for audio, backup, refresh in [(None, False, None), ('audio', True, None), ('audio', False, 'healthy')]:
                with self.assertRaises(ValueError):
                    network.run('player', 'video', BUILD, 'stall', backup, 40, 8000000,
                                refresh=refresh, audio_media=audio, fault_track='audio')
            origin.assert_not_called()

    def test_audio_fault_does_not_fault_the_video_origin(self):
        video, audio = Mock(), Mock()
        with patch.object(network, 'FaultOrigins', side_effect=[video, audio]) as origin, \
                patch.object(network.subprocess, 'Popen', side_effect=RuntimeError('unavailable player')):
            with self.assertRaisesRegex(RuntimeError, 'unavailable player'):
                network.run('player', 'video', BUILD, 'stall', False, 40, 8000000, 0, 17,
                            refresh='same', audio_media='audio', fault_track='audio')
        self.assertEqual([call.args for call in origin.call_args_list], [
            ('video', 'healthy', False, 8000000, 0, 17), ('audio', 'stall', False, 8000000, 0, 17)])
        video.close.assert_called_once()
        audio.close.assert_called_once()

    def test_split_watch_requires_consecutive_audio_engine_and_render_progress(self):
        rows = [dict(audio_pts_s=str(t), elapsed_s=str(t), actual_ao='coreaudio', audio_present='1',
                     buffering='0', error='none', terminal='0', advancing='1', raw_engine_advancing='1',
                     raw_render_advancing='1') for t in range(20, 26)]
        self.assertTrue(network.split_track_progress(rows, 23))
        self.assertFalse(network.split_track_progress(rows, 24))
        for change in (dict(audio_pts_s='22'), dict(audio_pts_s='nan'), dict(actual_ao='unavailable'),
                       dict(audio_present='0'), dict(terminal='1'), dict(raw_render_advancing='0'),
                       dict(raw_engine_advancing='0'), dict(buffering='1'), dict(error='present')):
            with self.subTest(change=change):
                faulty = rows[:3] + [dict(rows[3], **change)] + rows[4:]
                self.assertFalse(network.split_track_progress(faulty, 20))

    def test_split_setup_closes_origins_on_server_or_player_error(self):
        for player_error in (False, True):
            video = Mock(primary_url='http://127.0.0.1:9000/primary/media.mp4')
            audio = Mock(primary_url='http://127.0.0.1:9001/primary/media.mp4')
            second = audio if player_error else RuntimeError('unavailable audio')
            with patch.object(network, 'FaultOrigins', side_effect=[video, second]), \
                    patch.object(network.subprocess, 'Popen', side_effect=RuntimeError('unavailable player')) as start:
                with self.assertRaisesRegex(RuntimeError, 'unavailable player' if player_error else 'unavailable audio'):
                    network.run('player', 'video', BUILD, 'healthy', False, 40, 8000000, audio_media='audio')
                video.close.assert_called_once()
                if player_error:
                    audio.close.assert_called_once()
                    args = start.call_args.args[0]
                    self.assertEqual(args[args.index('--perf-network-audio') + 1], audio.primary_url)
                    self.assertEqual(args[args.index('--perf-network') + 1], video.primary_url)
                else:
                    start.assert_not_called()

    def test_navigation_requires_all_pause_and_resume_phases(self):
        lines = [f'PERF navigation {event} result=PASS' for event in ('PAUSE', 'RESUME', 'LIVETEXT')]
        lines += [f'PERF navigation {event} phase={phase} result=PASS'
                  for phase in ('initial', 'reload', 'user-pause') for event in ('DELAYED_LOAD', 'DELAYED_RESUME')]
        lines += [f'PERF navigation PAUSE_TRACE phase={phase} published={trace} result=PASS'
                  for phase, trace in [('initial', '01'), ('reload', '01'), ('user-pause', '0101'), ('user-resume', '1010')]]
        self.assertTrue(navigation_complete('\n'.join(lines)))
        for expected, transient in [('0101', '010101'), ('1010', '101010')]:
            self.assertFalse(navigation_complete('\n'.join(lines).replace(f'published={expected}', f'published={transient}')))
        for i in range(len(lines)):
            incomplete = lines[:i] + lines[i + 1:] + [lines[i].replace('PASS', 'FAIL'), 'PERF complete']
            self.assertFalse(navigation_complete('\n'.join(incomplete)))
        self.assertFalse(navigation_complete('PERF playback END result=PASS\nPERF complete'))

    def test_shader_matrix_rejects_unmounted_players_and_unapplied_presets(self):
        data = dict(renderReady=True, time=4, viewportPixels=[1280, 720], shaderRequested=True,
                    render='frames=120 size=1280x720 sampleFrame=120 sampledPeak=1 sampleHash=a1 shaderLinks=3 linkFailures=0',
                    metricSamples=[{'mediaSecond': 1}, {'mediaSecond': 3}])
        baseline = dict(sampleHash='b1', shaderLinks='1')
        def failures(**changes):
            return render_failures(dict(data, **changes), 'Anime4K/LowA', baseline, True)
        self.assertEqual(failures(), [])
        self.assertIn('no playback', failures(renderReady=False, time=0, render=''))
        self.assertIn('viewport', failures(viewportPixels=[0, 0]))
        self.assertIn('media clock', failures(metricSamples=[{'mediaSecond': 0}]))
        for field, replacement in [('sampleHash=a1', 'sampleHash=0'), ('sampledPeak=1', 'sampledPeak=nan'),
                                   ('sampleFrame=120', 'sampleFrame=121')]:
            self.assertIn('missing frame evidence', failures(render=data['render'].replace(field, replacement)))
        self.assertIn('no difference from reference', failures(render=data['render'].replace('a1', 'b1')))
        self.assertIn('no extra shader links', failures(render=data['render'].replace('shaderLinks=3', 'shaderLinks=1')))
        self.assertIn('shader link', failures(render=data['render'].replace('linkFailures=0', 'linkFailures=1')))

    def test_scroll_resources_ignore_startup_and_report_sampled_peak(self):
        self.assertEqual(resource_summary([(3, 4, 10000), (4, 5, 22528), (5, 6.5, 1024)]),
                         dict(sample_seconds=2, sample_count=3, process_cpu_pct=125.0, sampled_peak_rss_mib=22.0))
        for incomplete in ([], [(4, 2, 1)], [(4, 2, 1), (4, 3, 1)], [(4, 2, 1), (5, 1, 1)]):
            with self.assertRaises(RuntimeError):
                resource_summary(incomplete)

    @staticmethod
    def terminal_sample(at, terminal_at=25, **changes):
        sample = dict(elapsed_s=str(at), terminal='1', terminal_elapsed_s=str(terminal_at),
                      terminal_settled_elapsed_s=str(at), error='present', buffering='0',
                      advancing='0', raw_advancing='0', raw_render_advancing='0',
                      engine_idle='1', raw_engine_advancing='0', origin_active_requests='0',
                      origin_requests='4', origin_bytes='65536', observed_elapsed_s=str(at),
                      relay_inflight='0', relay_connections='0')
        sample.update(changes)
        return sample

    def test_transient_error_cannot_satisfy_terminal_deadline(self):
        transient = self.terminal_sample(2, terminal='0', terminal_elapsed_s='-1')
        samples = [transient, self.terminal_sample(50, 50), self.terminal_sample(51, 50)]
        result = terminal_outcome(samples, 0, 30)
        self.assertEqual(result['terminal_settled_s'], 50)
        self.assertFalse(result['bounded_error'])

    def test_true_terminal_holds_within_deadline(self):
        samples = [self.terminal_sample(25), self.terminal_sample(26)]
        self.assertTrue(terminal_outcome(samples, 0, 30)['bounded_error'])

    def test_terminal_rejects_nonfinite_timestamps_including_followup_samples(self):
        for name in ('elapsed_s', 'terminal_elapsed_s', 'observed_elapsed_s'):
            for value in ('nan', 'inf', '-inf'):
                for index in (0, 1, 2):
                    with self.subTest(name=name, value=value, index=index):
                        samples = [self.terminal_sample(at) for at in range(25, 28)]
                        samples[index][name] = value
                        outcome = terminal_outcome(samples, 0, 30)
                        self.assertFalse(outcome['bounded_error'])
                        json.dumps(outcome, allow_nan=False)

    def test_terminal_resource_convergence_must_meet_deadline(self):
        samples = [self.terminal_sample(25, relay_inflight='1', relay_connections='1'),
                   self.terminal_sample(31), self.terminal_sample(32)]
        result = terminal_outcome(samples, 0, 30)
        self.assertEqual(result['terminal_settled_s'], 31)
        self.assertFalse(result['bounded_error'])

    def test_terminal_must_stay_stopped(self):
        for changes in (dict(terminal='0'), dict(error='none'), dict(buffering='1'),
                        dict(advancing='1'), dict(raw_advancing='1'), dict(raw_render_advancing='1'),
                        dict(engine_idle='0'), dict(raw_engine_advancing='1'), dict(origin_active_requests='1'),
                        dict(origin_requests='5'), dict(origin_bytes='65537'),
                        dict(relay_connections='1'), dict(relay_inflight='1'),
                        dict(terminal_elapsed_s='26')):
            with self.subTest(changes=changes):
                samples = [self.terminal_sample(25), self.terminal_sample(26, **changes),
                           self.terminal_sample(27)]
                self.assertFalse(terminal_outcome(samples, 0, 30)['bounded_error'])

    def test_first_terminal_tail_update_delays_settlement(self):
        samples = [self.terminal_sample(25, raw_advancing='1', raw_render_advancing='1'),
                   self.terminal_sample(26), self.terminal_sample(27)]
        result = terminal_outcome(samples, 0, 30)
        self.assertTrue(result['bounded_error'])
        self.assertEqual(result['terminal_settled_s'], 26)
        self.assertFalse(terminal_outcome(samples, 0, 25)['bounded_error'])

    def test_terminal_requires_explicit_state_and_later_observation(self):
        self.assertFalse(terminal_outcome([self.terminal_sample(25)], 0, 30)['bounded_error'])
        self.assertFalse(terminal_outcome([], 0, 30)['bounded_error'])
        samples = [self.terminal_sample(25, terminal='0'), self.terminal_sample(26, terminal='0')]
        self.assertFalse(terminal_outcome(samples, 0, 30)['bounded_error'])

    def test_frozen_ui_cannot_hide_busy_engine_or_origin_past_deadline(self):
        for busy in (dict(engine_idle='0'), dict(origin_active_requests='1'),
                     dict(engine_idle='0', raw_engine_advancing='1')):
            with self.subTest(busy=busy):
                samples = [self.terminal_sample(25, **busy), self.terminal_sample(26, **busy),
                           self.terminal_sample(50), self.terminal_sample(51)]
                result = terminal_outcome(samples, 0, 30)
                self.assertEqual(result['terminal_settled_s'], 50)
                self.assertFalse(result['bounded_error'])

    def test_engine_and_origin_may_finish_teardown_before_deadline(self):
        samples = [self.terminal_sample(23, terminal_at=23, engine_idle='0', raw_engine_advancing='1'),
                   self.terminal_sample(24, terminal_at=23, origin_active_requests='1'),
                   self.terminal_sample(25, terminal_at=23), self.terminal_sample(26, terminal_at=23)]
        result = terminal_outcome(samples, 0, 30)
        self.assertEqual(result['terminal_settled_s'], 25)
        self.assertTrue(result['bounded_error'])

    def test_delayed_origin_observation_cannot_backdate_settlement(self):
        samples = [self.terminal_sample(25, observed_elapsed_s='50'),
                   self.terminal_sample(26, observed_elapsed_s='51')]
        result = terminal_outcome(samples, 0, 30)
        self.assertEqual(result['terminal_settled_s'], 50)
        self.assertFalse(result['bounded_error'])

    def test_terminal_requires_engine_and_origin_evidence(self):
        for missing in ('engine_idle', 'raw_engine_advancing', 'origin_active_requests',
                        'origin_requests', 'origin_bytes', 'observed_elapsed_s'):
            with self.subTest(missing=missing):
                samples = [self.terminal_sample(25), self.terminal_sample(26)]
                for sample in samples:
                    sample.pop(missing)
                self.assertFalse(terminal_outcome(samples, 0, 30)['bounded_error'])
        samples = [self.terminal_sample(25, engine_idle='unknown'), self.terminal_sample(26, engine_idle='unknown')]
        self.assertFalse(terminal_outcome(samples, 0, 30)['bounded_error'])

    def test_private_output(self):
        value = scrub(str(BUILD / 'test/report.log') + '\nCookie: fixture-value\n'
                      'http://127.0.0.1/r/0123456789abcdef0123456789abcdef/stream.mp4')
        self.assertIn('.build/test/report.log', value)
        self.assertNotIn(str(Path.home()), value)
        self.assertNotIn('fixture-value', value)
        self.assertNotIn('0123456789abcdef', value)
        self.assertEqual(portable(BUILD / 'test/report.log'), '.build/test/report.log')
        for path in ('/usr/bin/vmmap', '/System/Library/Frameworks', '/Applications/Xcode.app', '/opt/homebrew/bin/mpv'):
            self.assertNotIn(path, scrub('Analysis Tool: ' + path))

    def test_playback_failure_does_not_pass_with_complete_marker(self):
        BUILD.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=BUILD, prefix='diagnostic-check-') as directory:
            output = Path(directory)
            binary = output / 'fixture-player'
            binary.write_text('#!/bin/sh\necho "PERF playback END result=FAIL"\necho "PERF complete"\n')
            binary.chmod(0o700)
            with self.assertRaisesRegex(RuntimeError, 'incomplete diagnostic'):
                run_app(binary, [], 'fixture', output, 5)


if __name__ == '__main__':
    unittest.main()
