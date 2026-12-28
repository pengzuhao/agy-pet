using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Threading;
using AgyPet.Windows.Models;

namespace AgyPet.Windows.Services;

public sealed class AudioPlaybackService : IDisposable
{
    private readonly record struct QueueItem(AudioPlayEvent Event, long Generation);

    private readonly DaemonClient _daemon;
    private readonly Dispatcher? _uiDispatcher;
    private readonly string _tempDir;
    private readonly object _lock = new();
    private readonly Queue<QueueItem> _queue = new();
    private readonly SemaphoreSlim _signal = new(0);
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly Task _consumerTask;

    private CancellationTokenSource? _activeItemCts;
    private MediaPlayer? _activePlayer;
    private long _generation;
    private volatile bool _isMuted;
    private bool _disposed;
    private int _primitivesDisposed;

    public bool IsMuted
    {
        get => _isMuted;
        set
        {
            _isMuted = value;
            if (value)
            {
                Stop();
            }
        }
    }

    public AudioPlaybackService(DaemonClient daemon)
    {
        _daemon = daemon;
        _uiDispatcher = Application.Current?.Dispatcher;
        _tempDir = Path.Combine(Path.GetTempPath(), "agy-pet-audio");
        try
        {
            Directory.CreateDirectory(_tempDir);
        }
        catch (Exception ex)
        {
            Debug.WriteLine($"[AgyPet] Failed to create audio temp dir: {ex.Message}");
        }
        _consumerTask = Task.Run(ConsumerLoopAsync);
    }

    public Task PlayAsync(AudioPlayEvent ev)
    {
        if (ev == null || _isMuted || string.IsNullOrWhiteSpace(ev.Url))
        {
            return Task.CompletedTask;
        }

        lock (_lock)
        {
            if (_disposed || _isMuted)
            {
                return Task.CompletedTask;
            }

            if (ev.Interrupt)
            {
                StopLocked();
            }

            _queue.Enqueue(new QueueItem(ev, _generation));
            _signal.Release();
        }

        return Task.CompletedTask;
    }

    public void Stop()
    {
        lock (_lock)
        {
            if (_disposed) return;
            StopLocked();
        }
    }

    public void Cancel() => Stop();

    private void StopLocked()
    {
        _generation++;
        _queue.Clear();

        // Drain stale semaphore permits so ConsumerLoopAsync does not wake spuriously.
        try
        {
            while (_signal.Wait(0)) { }
        }
        catch (ObjectDisposedException)
        {
            // Ignore if already disposed.
        }

        try { _activeItemCts?.Cancel(); } catch { }

        var player = _activePlayer;
        if (player != null)
        {
            StopPlayerOnDispatcher(player);
        }
    }

    private void StopPlayerOnDispatcher(MediaPlayer player)
    {
        var dispatcher = _uiDispatcher ?? Application.Current?.Dispatcher;
        if (dispatcher == null || dispatcher.HasShutdownStarted || dispatcher.HasShutdownFinished)
        {
            return;
        }

        void DoStop()
        {
            try { player.Stop(); } catch { }
            try { player.Close(); } catch { }
        }

        if (dispatcher.CheckAccess())
        {
            DoStop();
        }
        else
        {
            try
            {
                _ = dispatcher.BeginInvoke(DoStop);
            }
            catch
            {
                // Ignore if dispatcher is shutting down.
            }
        }
    }

    private async Task ConsumerLoopAsync()
    {
        var disposeCt = _disposeCts.Token;
        while (!disposeCt.IsCancellationRequested)
        {
            try
            {
                await _signal.WaitAsync(disposeCt).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }

            QueueItem item;
            CancellationTokenSource itemCts;
            lock (_lock)
            {
                if (_disposed || _isMuted || _queue.Count == 0)
                {
                    continue;
                }

                item = _queue.Dequeue();
                if (item.Generation != _generation)
                {
                    continue;
                }

                itemCts = CancellationTokenSource.CreateLinkedTokenSource(disposeCt);
                _activeItemCts = itemCts;
            }

            try
            {
                await PlayItemAsync(item, itemCts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                // Expected on Stop()/Cancel()/barge-in or Dispose().
            }
            catch (Exception ex)
            {
                Debug.WriteLine($"[AgyPet] Audio playback error ({item.Event.Url}): {ex.Message}");
            }
            finally
            {
                lock (_lock)
                {
                    if (ReferenceEquals(_activeItemCts, itemCts))
                    {
                        _activeItemCts = null;
                    }
                }
                itemCts.Dispose();
            }
        }
    }

    private async Task PlayItemAsync(QueueItem item, CancellationToken ct)
    {
        if (ct.IsCancellationRequested || _isMuted)
        {
            return;
        }

        var audioBytes = await _daemon.DownloadBytesAsync(item.Event.Url, ct).ConfigureAwait(false);
        if (audioBytes == null || audioBytes.Length < 12 || ct.IsCancellationRequested || _isMuted)
        {
            return;
        }

        await PlayWithMediaPlayerAsync(audioBytes, item.Event.Url, item.Generation, ct).ConfigureAwait(false);
    }

    private async Task PlayWithMediaPlayerAsync(byte[] audioBytes, string url, long expectedGeneration, CancellationToken ct)
    {
        var dispatcher = _uiDispatcher ?? Application.Current?.Dispatcher;
        if (dispatcher == null || dispatcher.HasShutdownStarted || dispatcher.HasShutdownFinished)
        {
            Debug.WriteLine($"[AgyPet] Skipping audio playback ({url}): WPF Dispatcher unavailable.");
            return;
        }

        string ext = DetectAudioExtension(audioBytes, url);
        Directory.CreateDirectory(_tempDir);
        string tempPath = Path.Combine(_tempDir, $"clip-{Guid.NewGuid():N}{ext}");

        MediaPlayer? player = null;
        EventHandler? endedHandler = null;
        EventHandler<ExceptionEventArgs>? failedHandler = null;

        try
        {
            await File.WriteAllBytesAsync(tempPath, audioBytes, ct).ConfigureAwait(false);

            var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

            bool started = await dispatcher.InvokeAsync(() =>
            {
                lock (_lock)
                {
                    if (_disposed || _isMuted || ct.IsCancellationRequested || expectedGeneration != _generation)
                    {
                        return false;
                    }
                }

                var mp = new MediaPlayer();
                endedHandler = (_, _) => tcs.TrySetResult(true);
                failedHandler = (_, args) =>
                {
                    Debug.WriteLine($"[AgyPet] MediaPlayer failed ({url}): {args.ErrorException?.Message ?? "unknown decode error"}");
                    tcs.TrySetResult(false);
                };

                mp.MediaEnded += endedHandler;
                mp.MediaFailed += failedHandler;

                lock (_lock)
                {
                    if (_disposed || _isMuted || ct.IsCancellationRequested || expectedGeneration != _generation)
                    {
                        mp.MediaEnded -= endedHandler;
                        mp.MediaFailed -= failedHandler;
                        try { mp.Close(); } catch { }
                        return false;
                    }
                    _activePlayer = mp;
                    player = mp;
                }

                mp.Open(new Uri(tempPath, UriKind.Absolute));
                mp.Play();
                return true;
            }, DispatcherPriority.Normal, ct).Task.ConfigureAwait(false);

            if (!started)
            {
                return;
            }

            using var cancelReg = ct.Register(() =>
            {
                tcs.TrySetCanceled(ct);
                if (player != null)
                {
                    StopPlayerOnDispatcher(player);
                }
            });

            await tcs.Task.ConfigureAwait(false);
        }
        finally
        {
            if (player != null)
            {
                lock (_lock)
                {
                    if (ReferenceEquals(_activePlayer, player))
                    {
                        _activePlayer = null;
                    }
                }

                if (!dispatcher.HasShutdownStarted && !dispatcher.HasShutdownFinished)
                {
                    try
                    {
                        await dispatcher.InvokeAsync(() =>
                        {
                            if (endedHandler != null) player.MediaEnded -= endedHandler;
                            if (failedHandler != null) player.MediaFailed -= failedHandler;
                            try { player.Stop(); } catch { }
                            try { player.Close(); } catch { }
                        }).Task.ConfigureAwait(false);
                    }
                    catch
                    {
                        // Ignore shutdown race.
                    }
                }
            }

            TryDeleteTempFile(tempPath);
        }
    }

    private static string DetectAudioExtension(byte[] data, string url)
    {
        if (data.Length >= 12 &&
            data[0] == (byte)'R' && data[1] == (byte)'I' && data[2] == (byte)'F' && data[3] == (byte)'F' &&
            data[8] == (byte)'W' && data[9] == (byte)'A' && data[10] == (byte)'V' && data[11] == (byte)'E')
        {
            return ".wav";
        }
        if (data.Length >= 4 &&
            data[0] == (byte)'O' && data[1] == (byte)'g' && data[2] == (byte)'g' && data[3] == (byte)'S')
        {
            return ".ogg";
        }
        if (data.Length >= 4 &&
            data[0] == (byte)'f' && data[1] == (byte)'L' && data[2] == (byte)'a' && data[3] == (byte)'C')
        {
            return ".flac";
        }
        if ((data.Length >= 3 && data[0] == (byte)'I' && data[1] == (byte)'D' && data[2] == (byte)'3') ||
            (data.Length >= 2 && data[0] == 0xFF && (data[1] & 0xE0) == 0xE0))
        {
            return ".mp3";
        }
        if (data.Length >= 8 &&
            data[4] == (byte)'f' && data[5] == (byte)'t' && data[6] == (byte)'y' && data[7] == (byte)'p')
        {
            return ".m4a";
        }

        try
        {
            var cleanPath = url;
            int q = cleanPath.IndexOfAny(new[] { '?', '#' });
            if (q >= 0) cleanPath = cleanPath[..q];
            var ext = Path.GetExtension(cleanPath)?.ToLowerInvariant();
            if (ext is ".wav" or ".mp3" or ".ogg" or ".m4a" or ".aac" or ".flac" or ".wma")
            {
                return ext;
            }
        }
        catch
        {
            // Fall through to default.
        }

        return ".wav";
    }

    private static void TryDeleteTempFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
            // Media Foundation may release file handle asynchronously; best-effort cleanup.
        }
    }

    private void DisposeSyncPrimitivesOnce()
    {
        if (Interlocked.Exchange(ref _primitivesDisposed, 1) != 0) return;
        try { _signal.Dispose(); } catch { }
        try { _disposeCts.Dispose(); } catch { }
    }

    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed) return;
            _disposed = true;
            StopLocked();
            try { _disposeCts.Cancel(); } catch { }
        }

        bool completed;
        try
        {
            completed = _consumerTask.Wait(TimeSpan.FromMilliseconds(500));
        }
        catch
        {
            completed = _consumerTask.IsCompleted;
        }

        if (completed)
        {
            DisposeSyncPrimitivesOnce();
        }
        else
        {
            // Dispose reliably once ConsumerLoopAsync finishes unwinding instead of leaking handles.
            _ = _consumerTask.ContinueWith(
                _ => DisposeSyncPrimitivesOnce(),
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }
}
