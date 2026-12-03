using Microsoft.Gaming.XboxGameBar;
using Microsoft.Gaming.XboxGameBar.Input;
using Microsoft.UI.Xaml.Controls;
using NLog;
using Shared.Data;
using Shared.Utilities;
using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Runtime.CompilerServices;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Windows.ApplicationModel;
using Windows.Data.Json;
using Windows.Foundation;
using Windows.Foundation.Metadata;
using Windows.UI.Core;
using Windows.UI.Xaml;
using Windows.UI.Xaml.Controls;
using Windows.UI.Xaml.Controls.Primitives;
using Windows.UI.Xaml.Media;
using Windows.UI.Xaml.Media.Animation;
using Windows.UI.Xaml.Media.Imaging;
using Windows.UI.Xaml.Navigation;
using Windows.System.Power;
using Windows.Storage;
using Windows.System;
using Windows.UI.Xaml.Input;
using System.Runtime.InteropServices;
using Windows.UI;
using XboxGamingBar.Data;
using XboxGamingBar.Event;
using XboxGamingBar.IPC;
using XboxGamingBar.QuickSettings;
using Shared.Enums;

namespace XboxGamingBar
{
    public sealed partial class GamingWidget
    {

        /// <summary>
        /// 1 while a connect loop is running. Static because App.PipeClient is process-wide: two widget
        /// instances racing on it is the same defect as one instance racing with itself.
        /// </summary>
        private static int pipeConnectLoopRunning;

        /// <summary>
        /// Set when a connect request arrives while a loop is already running. A refused request must
        /// never be DROPPED — that is what turned a noisy-but-self-healing widget into a silent dead
        /// one in 0.1.8.126: the guard below refused the reconnect at 20:16:52 and nothing ever asked
        /// again, so the widget sat unconnected with no attempt in the log. Before the guard existed,
        /// the sheer number of duplicate requests hid the loss — one of the fifty-three eventually got
        /// through. Removing the redundancy without replacing it is what exposed it.
        /// </summary>
        private static int pipeConnectRerequested;
        private NamedPipeClient onexAttachedPipe;

        private bool OwnsOnexPipeUi() => !isUnloading && ReferenceEquals(this, App.GetActiveGamingWidget());

        private async Task<bool> TryAttachOnexPipeAsync(NamedPipeClient owner, bool inherited)
        {
            bool started = false;
            bool attached = TryRunForOnexConnection(owner, () =>
            {
                if (ReferenceEquals(onexAttachedPipe, owner)) return;
                if (!App.TrySubscribeToConnectedPipe(owner, RegisterPipeHandlers, RemovePipeHandlers)) return;
                onexAttachedPipe = owner;
                started = true;
            });
            if (!started) return attached && ReferenceEquals(onexAttachedPipe, owner);

            bool completed = false;
            try
            {
                if (inherited)
                {
                    // Ready on the previous page is not ready on this page.
                    if (!await TryReadOnexConnectionStateAsync(owner,
                        new Windows.Foundation.Collections.ValueSet { ["OnexWidgetReady"] = false }, _ => { }))
                        return false;
                    Logger.Info("ONEX new widget page attached to existing Bridge connection.");
                }
                if (!OwnsOnexPipeUi() || !App.IsCurrentConnectedPipeClient(owner)) return false;
                completed = await SyncOnexConnectedPageAsync(owner);
                if (completed) await RecordWidgetIpcProbeAsync(owner);
                return completed;
            }
            catch (Exception ex)
            {
                Logger.Error($"ONEX widget page sync failed: {ex}");
                return false;
            }
            finally
            {
                if (!completed)
                    App.TryRunForCurrentPipeClient(owner, () =>
                    {
                        if (!ReferenceEquals(onexAttachedPipe, owner)) return;
                        onexAttachedPipe = null;
                        RemovePipeHandlers();
                    });
            }
        }

        private async Task RecordWidgetIpcProbeAsync(NamedPipeClient owner)
        {
            try
            {
                var folder = ApplicationData.Current.LocalFolder;
                string arm = Path.Combine(folder.Path, "onex-widget-ipc-probe.arm");
                if (!File.Exists(arm)) return;
                Guid run;
                using (var marker = new FileStream(arm, FileMode.Open, FileAccess.Read, FileShare.Read))
                using (var reader = new StreamReader(marker))
                {
                    if (marker.Length != 32 || !Guid.TryParseExact(reader.ReadToEnd(), "N", out run)) return;
                }
                var probe = owner.ProbeServerProcess();
                if (!OwnsOnexPipeUi() || !App.IsCurrentConnectedPipeClient(owner)) return;
                var report = new JsonObject
                {
                    ["run"] = JsonValue.CreateStringValue(run.ToString("N")),
                    ["mode"] = JsonValue.CreateStringValue(widget == null ? "Standalone" : "GameBar"),
                    ["widgetPid"] = JsonValue.CreateNumberValue(Windows.System.Diagnostics.ProcessDiagnosticInfo.GetForCurrentProcess().ProcessId),
                    ["serverPid"] = JsonValue.CreateNumberValue(probe.ServerPid),
                    ["pipeError"] = JsonValue.CreateNumberValue(probe.PipeError),
                    ["processError"] = JsonValue.CreateNumberValue(probe.ProcessError)
                };
                var reportFile = await folder.CreateFileAsync("onex-widget-ipc-probe.json", CreationCollisionOption.ReplaceExisting);
                await FileIO.WriteTextAsync(reportFile, report.Stringify());
            }
            catch (Exception error) { Logger.Warn($"Widget IPC probe failed: {error.Message}"); }
        }

        /// <summary>
        /// Attempts to connect to the helper via Named Pipe, ONE loop at a time.
        /// Runs in background and triggers PipeConnected event on success.
        ///
        /// The single-loop guard is the point. Every caller here is fire-and-forget, and
        /// LaunchHelperWithGuardsAsync starts one of these each time it finds the helper already
        /// alive — which is every pipe disconnect. Its isLaunchingHelper flag only covers *launching*
        /// a helper, never connecting to one, so nothing used to stop the loops from stacking up.
        ///
        /// Measured 2026-08-02: a version mismatch made the widget connect and hang up on itself 53
        /// times in 114 s, leaving that many loops racing. Each iteration disconnects before it
        /// reconnects, so one loop's successful connect was torn down by the next loop's disconnect —
        /// two "Disconnecting"/"Connecting" pairs landed on the same millisecond. The widget then
        /// reported "Connected to helper via Named Pipe!" while App.IsConnected stayed false and every
        /// property sync answered "no connection". A dead connection that believes it is alive.
        ///
        /// The trigger was the version race (fixed separately in the helper), but the stacking is the
        /// older defect and it will outlive any particular trigger: any burst of disconnects reaches
        /// this same state. Refusing a second loop is what makes that impossible.
        /// </summary>
        private async Task TryConnectPipeAsync()
        {
            if (OnexFrontend.UsesOwnBackend)
            {
                if (!OwnsOnexPipeUi()) return;
                if (await TryAttachOnexPipeAsync(App.PipeClient, inherited: true)) return;
                if (!OwnsOnexPipeUi()) return;
            }
            if (System.Threading.Interlocked.Exchange(ref pipeConnectLoopRunning, 1) == 1)
            {
                // Hand the request to the loop that is already running instead of discarding it.
                System.Threading.Volatile.Write(ref pipeConnectRerequested, 1);
                Logger.Info("Pipe connect loop already running - re-arming it instead of starting a second one");
                return;
            }

            try
            {
                do
                {
                    System.Threading.Volatile.Write(ref pipeConnectRerequested, 0);
                    await ConnectPipeLoopAsync();
                }
                // Someone asked again while we were running, and we are still not connected: start the
                // attempt budget over rather than returning. This is what makes a request that arrived
                // three seconds too early (the helper had not yet corrected its version) still count.
                while ((!OnexFrontend.UsesOwnBackend || OwnsOnexPipeUi())
                       && System.Threading.Interlocked.Exchange(ref pipeConnectRerequested, 0) == 1
                       && App.PipeClient?.IsConnected != true);
            }
            finally { System.Threading.Interlocked.Exchange(ref pipeConnectLoopRunning, 0); }

            // A request that landed between the last check and releasing the flag would still be lost —
            // the very defect this method exists to close. Picked up here, after the flag is free, so
            // the call below can take it.
            bool requested = System.Threading.Interlocked.Exchange(ref pipeConnectRerequested, 0) == 1;
            if (OnexFrontend.UsesOwnBackend && !OwnsOnexPipeUi())
            {
                var current = App.GetActiveGamingWidget();
                if (current != null && current != this && (requested || App.IsConnected))
                    current.TryRunOnDispatcher(() => { _ = current.TryConnectPipeAsync(); }, "Bridge connection handoff");
                return;
            }
            if (requested
                && App.PipeClient?.IsConnected != true)
            {
                Logger.Info("Pipe connect request arrived as the loop was ending - running it now");
                _ = TryConnectPipeAsync();
            }
        }

        /// <summary>The retry loop itself. Only ever entered through TryConnectPipeAsync.</summary>
        private async Task ConnectPipeLoopAsync()
        {
            // Retry duration must cover the elevation scenario:
            // - MSIX helper launches, checks elevation, launches --setup (UAC prompt)
            // - User approves UAC
            // - Setup helper deploys, creates task, runs task, exits
            // - Elevated helper starts from deployed location
            // - Pipe server starts
            // This can take 15-30 seconds total
            //
            // Use fast retries (500ms timeout + 250ms delay) for the first 10 attempts (~7.5s)
            // to minimize reconnection latency when helper is already running.
            // Then slow down for the remaining attempts to cover UAC/setup scenarios.
            const int maxAttempts = 80;
            const int fastTimeoutMs = 500;
            const int slowTimeoutMs = 1500;
            const int fastDelayMs = 250;
            const int slowDelayMs = 1000;
            const int fastAttempts = 10; // ~7.5s of fast retries
            var startTime = DateTime.Now;
            bool shownInitialSetupBanner = false;

            for (int attempt = 1; attempt <= maxAttempts; attempt++)
            {
                if (OnexFrontend.UsesOwnBackend && !OwnsOnexPipeUi()) return;
                if (App.PipeClient?.IsConnected == true)
                {
                    Logger.Info("Pipe already connected");
                    if (OnexFrontend.UsesOwnBackend)
                        await TryAttachOnexPipeAsync(App.PipeClient, inherited: true);
                    return;
                }

                bool isFastPhase = attempt <= fastAttempts;
                int timeoutMs = isFastPhase ? fastTimeoutMs : slowTimeoutMs;
                int delayMs = isFastPhase ? fastDelayMs : slowDelayMs;

                // Only log every 10 attempts to reduce noise
                if (attempt == 1 || attempt % 10 == 0)
                {
                    Logger.Info($"Attempting pipe connection ({attempt}/{maxAttempts}, timeout={timeoutMs}ms)...");
                }

                // After 8 seconds, show InitialSetup banner (likely UAC/setup in progress)
                if (!shownInitialSetupBanner && (DateTime.Now - startTime).TotalSeconds >= 8)
                {
                    shownInitialSetupBanner = true;
                    await Dispatcher.RunAsync(CoreDispatcherPriority.Normal, () =>
                    {
                        ShowConnectionBanner(BannerState.InitialSetup);
                    });
                }

                var owner = await App.ConnectPipeAsync(timeoutMs);
                if (OnexFrontend.UsesOwnBackend)
                {
                    if (!OwnsOnexPipeUi()) return;
                    if (await TryAttachOnexPipeAsync(owner, inherited: false))
                    {
                        Logger.Info($"ONEX Bridge connected and widget page synced (attempt {attempt}).");
                        return;
                    }
                }
                else if (App.TrySubscribeToConnectedPipe(owner, RegisterPipeHandlers, RemovePipeHandlers))
                {
                    Task connectionActions = null;
                    App.TryRunForCurrentConnectedPipeClient(owner, () =>
                    {
                        Logger.Info($"Connected to helper via Named Pipe! (attempt {attempt}, {(DateTime.Now - startTime).TotalMilliseconds:F0}ms elapsed)");
                        connectionActions = OnPipeConnectedAsync(owner);
                    });
                    if (connectionActions != null)
                    {
                        await connectionActions;
                        return;
                    }
                }

                // Wait before next attempt
                if (attempt < maxAttempts)
                {
                    await Task.Delay(delayMs);
                }
            }

            Logger.Warn($"Failed to connect via pipe after {maxAttempts} attempts ({(DateTime.Now - startTime).TotalSeconds:F1}s)");
            if (OnexFrontend.UsesOwnBackend && !OwnsOnexPipeUi()) return;

            // Show disconnected banner so user knows connection failed
            await Dispatcher.RunAsync(CoreDispatcherPriority.Normal, () =>
            {
                ShowConnectionBanner(BannerState.Disconnected);
                // Kick on the heartbeat watcher so we auto-reconnect if the helper
                // appears later (e.g. long UAC prompt during update-debug completes
                // just after we gave up).
                StartHeartbeatWatcher();
            });
        }

        private void RegisterPipeHandlers()
        {
            RemovePipeHandlers();
            App.PipeMessageReceived += PipeClient_MessageReceived;
            App.PipeDisconnected += PipeClient_Disconnected;
        }

        private void RemovePipeHandlers()
        {
            App.PipeMessageReceived -= PipeClient_MessageReceived;
            App.PipeDisconnected -= PipeClient_Disconnected;
        }

        /// <summary>
        /// Polls helper_heartbeat.json every few seconds while we're in the
        /// "Disconnected" state. When the heartbeat's mtime or pid changes we
        /// assume a fresh helper has come up and fire a new pipe-connect attempt,
        /// so the user doesn't have to close/reopen the widget when UAC approval
        /// or slow setup pushed the helper past our retry budget.
        /// </summary>
        private void StartHeartbeatWatcher()
        {
            if (heartbeatWatcherTimer != null) return; // already running

            // Capture the CURRENT heartbeat snapshot so we only react to FRESHER
            // heartbeats, not the stale one that was there when we gave up.
            (heartbeatWatcherLastMtimeTicks, heartbeatWatcherLastPid) = ReadHeartbeatSnapshot();

            heartbeatWatcherTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
            heartbeatWatcherTimer.Tick += HeartbeatWatcher_Tick;
            heartbeatWatcherTimer.Start();
            Logger.Info($"Heartbeat watcher started (baseline mtime={heartbeatWatcherLastMtimeTicks}, pid={heartbeatWatcherLastPid})");
        }

        /// <summary>Stops the heartbeat watcher; called once we're connected again.</summary>
        private void StopHeartbeatWatcher()
        {
            if (heartbeatWatcherTimer == null) return;
            heartbeatWatcherTimer.Stop();
            heartbeatWatcherTimer.Tick -= HeartbeatWatcher_Tick;
            heartbeatWatcherTimer = null;
            Logger.Info("Heartbeat watcher stopped");
        }

        private void HeartbeatWatcher_Tick(object sender, object e)
        {
            // If we got connected via some other path, shut down.
            if (App.IsConnected)
            {
                StopHeartbeatWatcher();
                return;
            }
            if (heartbeatWatcherReconnectInFlight) return;

            var (mtime, pid) = ReadHeartbeatSnapshot();
            // Nothing there yet — keep polling quietly.
            if (pid == 0 || mtime == 0) return;
            // Same file we've already seen — nothing changed on the helper side.
            if (mtime == heartbeatWatcherLastMtimeTicks && pid == heartbeatWatcherLastPid) return;

            Logger.Info($"Heartbeat watcher detected helper activity (pid={pid}, mtime={mtime}); retrying pipe connect");
            heartbeatWatcherLastMtimeTicks = mtime;
            heartbeatWatcherLastPid = pid;
            heartbeatWatcherReconnectInFlight = true;

            // Hide the "Disconnected" banner and switch to the Reconnecting state
            // for the duration of the retry so the user sees progress.
            ShowConnectionBanner(BannerState.Reconnecting);

            // Run the reconnect on the UI dispatcher — TryConnectPipeAsync
            // eventually fires OnPipeConnectedAsync which touches Xaml
            // properties and Windows.Data.Json parsers, both of which are
            // WinRT single-apartment and reject calls from threadpool
            // threads (RPC_E_WRONG_THREAD, HRESULT 0x8001010E). Observed
            // after a long UAC gap during helper updates: the connect
            // itself succeeded but the post-connect sync exploded.
            var _ignored = Dispatcher.RunAsync(Windows.UI.Core.CoreDispatcherPriority.Normal, async () =>
            {
                try
                {
                    await TryConnectPipeAsync();
                }
                catch (Exception ex)
                {
                    Logger.Warn($"Heartbeat-watcher reconnect attempt threw: {ex.Message}");
                }
                finally
                {
                    heartbeatWatcherReconnectInFlight = false;
                }
            });
        }

        private static (long mtimeTicks, int pid) ReadHeartbeatSnapshot()
        {
            try
            {
                var path = Path.Combine(ApplicationData.Current.LocalFolder.Path, "helper_heartbeat.json");
                if (!File.Exists(path)) return (0, 0);
                var info = new FileInfo(path);
                long mtime = info.LastWriteTimeUtc.Ticks;
                int pid = 0;
                try
                {
                    var json = File.ReadAllText(path);
                    var m = Regex.Match(json, @"""pid""\s*:\s*(\d+)");
                    if (m.Success && int.TryParse(m.Groups[1].Value, out int parsedPid)) pid = parsedPid;
                }
                catch { /* mid-write is fine — mtime alone flags a change */ }
                return (mtime, pid);
            }
            catch { return (0, 0); }
        }

        /// <summary>
        /// Starts a timer that will force-launch the helper if connection isn't established within timeout.
        /// Call this when helper is detected as alive but not connected.
        /// </summary>
        private void StartReconnectionTimeoutTimer()
        {
            // Stop any existing timer
            StopReconnectionTimeoutTimer();

            // Don't start timer if already connected (via AppService or pipe)
            if (App.IsConnected)
            {
                Logger.Info("Reconnection timeout timer not started - already connected");
                return;
            }

            Logger.Info($"Starting reconnection timeout timer ({ReconnectionTimeoutSeconds}s)");

            reconnectionTimeoutTimer = new DispatcherTimer
            {
                Interval = TimeSpan.FromSeconds(ReconnectionTimeoutSeconds)
            };
            reconnectionTimeoutTimer.Tick += ReconnectionTimeoutTimer_Tick;
            reconnectionTimeoutTimer.Start();
        }

        /// <summary>
        /// Stops the reconnection timeout timer if running.
        /// </summary>
        private void StopReconnectionTimeoutTimer()
        {
            if (reconnectionTimeoutTimer != null)
            {
                Logger.Info("Stopping reconnection timeout timer");
                reconnectionTimeoutTimer.Stop();
                reconnectionTimeoutTimer.Tick -= ReconnectionTimeoutTimer_Tick;
                reconnectionTimeoutTimer = null;
            }
        }

        /// <summary>
        /// Called when reconnection timeout fires - force launch the helper.
        /// </summary>
        private async void ReconnectionTimeoutTimer_Tick(object sender, object e)
        {
            // Stop the timer first (it's a one-shot)
            StopReconnectionTimeoutTimer();

            // Check if we're now connected (race condition check)
            if (App.IsConnected)
            {
                Logger.Info("Reconnection timeout fired but already connected - skipping force launch");
                HideConnectionBanner();
                return;
            }

            Logger.Info("Reconnection timeout fired - force launching helper");
            await LaunchHelperWithGuardsAsync("Reconnection timeout", forceLaunch: true);
        }

    }
}
