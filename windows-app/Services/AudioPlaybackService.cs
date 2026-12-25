using System.IO;
using System.Media;
using AgyPet.Windows.Models;

namespace AgyPet.Windows.Services;

public sealed class AudioPlaybackService : IDisposable
{
    private readonly record struct QueueItem(AudioPlayEvent Event, long Generation);

    private readonly DaemonClient _daemon;
    private readonly object _lock = new();
    private readonly Queue<QueueItem> _queue = new();
    private readonly SemaphoreSlim _signal = new(0);
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly Task _consumerTask;

    private CancellationTokenSource? _activeItemCts;
    private SoundPlayer? _activePlayer;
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
        try { _activePlayer?.Stop(); } catch { }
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
            catch
            {
                // Keep consumer loop alive if a single clip fails to download or decode.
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

        var wavBytes = await _daemon.DownloadBytesAsync(item.Event.Url, ct).ConfigureAwait(false);
        if (wavBytes == null || wavBytes.Length < 44 || ct.IsCancellationRequested || _isMuted)
        {
            return;
        }

        await Task.Run(() => PlayWavSync(wavBytes, item.Generation, ct), ct).ConfigureAwait(false);
    }

    private void PlayWavSync(byte[] wavBytes, long expectedGeneration, CancellationToken ct)
    {
        using var stream = new MemoryStream(wavBytes, writable: false);
        using var player = new SoundPlayer(stream);

        try
        {
            player.Load();
        }
        catch
        {
            return;
        }

        lock (_lock)
        {
            if (_disposed || _isMuted || ct.IsCancellationRequested || expectedGeneration != _generation)
            {
                return;
            }
            _activePlayer = player;
        }

        try
        {
            using var cancelReg = ct.Register(() =>
            {
                try { player.Stop(); } catch { }
            });

            if (ct.IsCancellationRequested || _isMuted)
            {
                return;
            }

            player.PlaySync();
        }
        catch
        {
            // Ignore audio device / playback errors for individual utterances.
        }
        finally
        {
            lock (_lock)
            {
                if (ReferenceEquals(_activePlayer, player))
                {
                    _activePlayer = null;
                }
            }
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
