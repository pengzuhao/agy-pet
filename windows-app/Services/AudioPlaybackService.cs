using System.IO;
using System.Media;
using AgyPet.Windows.Models;

namespace AgyPet.Windows.Services;

public sealed class AudioPlaybackService : IDisposable
{
    private readonly DaemonClient _daemon;
    private readonly object _lock = new();
    private SoundPlayer? _player;
    private MemoryStream? _currentStream;
    private CancellationTokenSource? _playCts;

    public bool IsMuted { get; set; }

    public AudioPlaybackService(DaemonClient daemon)
    {
        _daemon = daemon;
    }

    public async Task PlayAsync(AudioPlayEvent ev)
    {
        if (IsMuted || string.IsNullOrWhiteSpace(ev.Url)) return;

        CancellationToken token;
        lock (_lock)
        {
            if (ev.Interrupt)
            {
                StopInternal();
            }
            _playCts?.Cancel();
            _playCts?.Dispose();
            _playCts = new CancellationTokenSource();
            token = _playCts.Token;
        }

        var wavBytes = await _daemon.DownloadBytesAsync(ev.Url, token);
        if (wavBytes == null || wavBytes.Length < 44 || token.IsCancellationRequested || IsMuted)
        {
            return;
        }

        lock (_lock)
        {
            if (token.IsCancellationRequested || IsMuted) return;
            StopInternal();
            try
            {
                _currentStream = new MemoryStream(wavBytes, writable: false);
                _player = new SoundPlayer(_currentStream);
                _player.Play();
            }
            catch
            {
                StopInternal();
            }
        }
    }

    public void Stop()
    {
        lock (_lock)
        {
            _playCts?.Cancel();
            StopInternal();
        }
    }

    private void StopInternal()
    {
        try { _player?.Stop(); } catch { }
        try { _player?.Dispose(); } catch { }
        try { _currentStream?.Dispose(); } catch { }
        _player = null;
        _currentStream = null;
    }

    public void Dispose()
    {
        lock (_lock)
        {
            _playCts?.Cancel();
            _playCts?.Dispose();
            _playCts = null;
            StopInternal();
        }
    }
}
