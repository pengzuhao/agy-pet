using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace AgyPet.Windows.Services;

/// <summary>
/// Zero-NuGet Windows microphone capture using Win32 <c>winmm.dll</c> WaveIn APIs.
/// Records 16kHz mono 16-bit signed PCM into pinned buffers and exports a standard 44-byte RIFF/WAVE payload.
/// </summary>
public sealed class VoiceCaptureService : IDisposable
{
    public const int SampleRate = 16000;
    public const int Channels = 1;
    public const int BitsPerSample = 16;
    public const int BlockAlign = Channels * (BitsPerSample / 8); // 2 bytes/sample
    public const int ByteRate = SampleRate * BlockAlign;          // 32000 bytes/sec
    public const int MaxDurationSeconds = 60;
    public const int MaxPcmBytes = ByteRate * MaxDurationSeconds; // 1,920,000 bytes (~1.83 MB)

    private const int RingBufferCount = 6;
    private const int BufferDurationMs = 100;
    private const int BufferSizeBytes = (ByteRate * BufferDurationMs) / 1000; // 3200 bytes

    private sealed class CaptureSlot
    {
        public readonly byte[] Data;
        public readonly WindowInterop.WaveHdr[] HeaderBox;
        public GCHandle DataHandle;
        public GCHandle HeaderHandle;
        public IntPtr DataPtr;
        public IntPtr HeaderPtr;
        public bool IsPrepared;
        public bool InQueue;

        public CaptureSlot(int bufferBytes)
        {
            Data = new byte[bufferBytes];
            HeaderBox = new WindowInterop.WaveHdr[1];
            try
            {
                DataHandle = GCHandle.Alloc(Data, GCHandleType.Pinned);
                HeaderHandle = GCHandle.Alloc(HeaderBox, GCHandleType.Pinned);
                DataPtr = DataHandle.AddrOfPinnedObject();
                HeaderPtr = HeaderHandle.AddrOfPinnedObject();
            }
            catch
            {
                FreeHandles();
                throw;
            }

            HeaderBox[0] = new WindowInterop.WaveHdr
            {
                lpData = DataPtr,
                dwBufferLength = (uint)bufferBytes,
                dwBytesRecorded = 0,
                dwUser = IntPtr.Zero,
                dwFlags = 0,
                dwLoops = 0,
                lpNext = IntPtr.Zero,
                reserved = IntPtr.Zero
            };
        }

        public void FreeHandles()
        {
            if (HeaderHandle.IsAllocated)
            {
                HeaderHandle.Free();
            }
            if (DataHandle.IsAllocated)
            {
                DataHandle.Free();
            }
            DataPtr = IntPtr.Zero;
            HeaderPtr = IntPtr.Zero;
            IsPrepared = false;
            InQueue = false;
        }
    }

    private readonly object _lifecycleLock = new();
    private readonly object _pcmLock = new();
    private readonly uint _headerSize = (uint)Marshal.SizeOf<WindowInterop.WaveHdr>();

    private IntPtr _hWaveIn = IntPtr.Zero;
    private CaptureSlot[]? _slots;
    private AutoResetEvent? _bufferEvent;
    private ManualResetEvent? _stopEvent;
    private bool _eventHandleRefAdded;
    private Thread? _captureThread;
    private MemoryStream? _pcmStream;
    private volatile bool _isRecording;
    private volatile bool _maxDurationNotified;
    private bool _disposed;

    public bool IsRecording => _isRecording;

    /// <summary>
    /// Raised on a ThreadPool thread if recording reaches the 60-second safety cap.
    /// </summary>
    public event Action? MaxDurationReached;

    public void Start()
    {
        lock (_lifecycleLock)
        {
            if (_disposed)
            {
                throw new ObjectDisposedException(nameof(VoiceCaptureService));
            }
            if (_isRecording)
            {
                throw new InvalidOperationException("录音已在进行中。");
            }
            if (_hWaveIn != IntPtr.Zero || _captureThread != null)
            {
                CleanupActiveSessionLocked(drainFinalBuffers: false);
                if (_hWaveIn != IntPtr.Zero || _captureThread != null)
                {
                    throw new InvalidOperationException("上一轮录音设备仍在释放中，请稍后重试。");
                }
            }

            if (WindowInterop.waveInGetNumDevs() == 0)
            {
                throw new InvalidOperationException("未检测到可用的麦克风设备，请检查系统音频输入设置。");
            }

            _maxDurationNotified = false;
            _pcmStream = new MemoryStream(ByteRate * 4);
            _bufferEvent = new AutoResetEvent(false);
            _stopEvent = new ManualResetEvent(false);

            try
            {
                _eventHandleRefAdded = false;
                _bufferEvent.SafeWaitHandle.DangerousAddRef(ref _eventHandleRefAdded);
                IntPtr eventHandle = _bufferEvent.SafeWaitHandle.DangerousGetHandle();

                var format = new WindowInterop.WaveFormatEx
                {
                    wFormatTag = WindowInterop.WaveFormatPcm,
                    nChannels = Channels,
                    nSamplesPerSec = SampleRate,
                    nAvgBytesPerSec = ByteRate,
                    nBlockAlign = BlockAlign,
                    wBitsPerSample = BitsPerSample,
                    cbSize = 0
                };

                uint openRes = WindowInterop.waveInOpen(
                    out _hWaveIn,
                    WindowInterop.WaveMapper,
                    ref format,
                    eventHandle,
                    IntPtr.Zero,
                    WindowInterop.CallbackEvent);

                if (openRes != WindowInterop.MmsysErrNoError || _hWaveIn == IntPtr.Zero)
                {
                    throw new InvalidOperationException($"无法打开麦克风：{WindowInterop.DescribeWaveInError(openRes)}");
                }

                _slots = new CaptureSlot[RingBufferCount];
                for (int i = 0; i < RingBufferCount; i++)
                {
                    var slot = new CaptureSlot(BufferSizeBytes);
                    _slots[i] = slot;

                    uint prepRes = WindowInterop.waveInPrepareHeader(_hWaveIn, slot.HeaderPtr, _headerSize);
                    if (prepRes != WindowInterop.MmsysErrNoError)
                    {
                        throw new InvalidOperationException($"准备音频缓冲区失败：{WindowInterop.DescribeWaveInError(prepRes)}");
                    }
                    slot.IsPrepared = true;

                    uint addRes = WindowInterop.waveInAddBuffer(_hWaveIn, slot.HeaderPtr, _headerSize);
                    if (addRes != WindowInterop.MmsysErrNoError)
                    {
                        throw new InvalidOperationException($"提交音频缓冲区失败：{WindowInterop.DescribeWaveInError(addRes)}");
                    }
                    slot.InQueue = true;
                }

                uint startRes = WindowInterop.waveInStart(_hWaveIn);
                if (startRes != WindowInterop.MmsysErrNoError)
                {
                    throw new InvalidOperationException($"启动麦克风录音失败：{WindowInterop.DescribeWaveInError(startRes)}");
                }

                _isRecording = true;
                var stopEv = _stopEvent;
                var bufEv = _bufferEvent;
                var hWaveIn = _hWaveIn;
                var slots = _slots;

                _captureThread = new Thread(() => CaptureLoop(hWaveIn, slots, stopEv, bufEv))
                {
                    IsBackground = true,
                    Name = "AgyPet.VoiceCapture"
                };
                _captureThread.Start();
            }
            catch
            {
                CleanupActiveSessionLocked(drainFinalBuffers: false);
                throw;
            }
        }
    }

    /// <summary>
    /// Stops recording cleanly and returns a standard 16kHz mono 16-bit PCM WAV byte array,
    /// or <see cref="Array.Empty{T}"/> if no audio samples were captured.
    /// </summary>
    public byte[] StopAndExportWav()
    {
        lock (_lifecycleLock)
        {
            bool hasPendingPcm;
            lock (_pcmLock)
            {
                hasPendingPcm = _pcmStream != null && _pcmStream.Length > 0;
            }
            if (!_isRecording && _hWaveIn == IntPtr.Zero && !hasPendingPcm)
            {
                return Array.Empty<byte>();
            }

            CleanupActiveSessionLocked(drainFinalBuffers: true);

            byte[] pcmBytes;
            lock (_pcmLock)
            {
                pcmBytes = _pcmStream != null ? _pcmStream.ToArray() : Array.Empty<byte>();
                _pcmStream?.Dispose();
                _pcmStream = null;
            }

            if (pcmBytes.Length == 0)
            {
                return Array.Empty<byte>();
            }

            return BuildWav(pcmBytes);
        }
    }

    private void CaptureLoop(
        IntPtr hWaveIn,
        CaptureSlot[] slots,
        ManualResetEvent stopEvent,
        AutoResetEvent bufferEvent)
    {
        var handles = new WaitHandle[] { stopEvent, bufferEvent };
        bool reachedCap = false;

        try
        {
            while (true)
            {
                int signaled = WaitHandle.WaitAny(handles, 200);
                if (signaled == 0)
                {
                    break;
                }

                reachedCap = DrainCompletedBuffers(hWaveIn, slots, requeue: true);
                if (reachedCap)
                {
                    break;
                }
            }
        }
        catch
        {
            // Exit loop safely on unexpected shutdown/handle state.
        }

        if (reachedCap)
        {
            // Always close WaveIn hardware cleanly on the 60s safety cap even if UI dispatcher
            // never invokes StopAndExportWav(), while retaining _pcmStream for export.
            lock (_lifecycleLock)
            {
                if (_hWaveIn == hWaveIn)
                {
                    CleanupActiveSessionLocked(drainFinalBuffers: true);
                }
            }
            NotifyMaxDurationReachedOnce();
        }
    }

    private bool DrainCompletedBuffers(IntPtr hWaveIn, CaptureSlot[] slots, bool requeue)
    {
        bool capReached = false;

        foreach (var slot in slots)
        {
            if (slot == null || !slot.InQueue || slot.HeaderPtr == IntPtr.Zero)
            {
                continue;
            }

            var hdr = Marshal.PtrToStructure<WindowInterop.WaveHdr>(slot.HeaderPtr);
            if ((hdr.dwFlags & WindowInterop.WhdrDone) == 0)
            {
                continue;
            }

            slot.InQueue = false;
            int recorded = (int)Math.Min(hdr.dwBytesRecorded, (uint)slot.Data.Length);
            if (recorded > 0)
            {
                lock (_pcmLock)
                {
                    if (_pcmStream != null)
                    {
                        int remaining = MaxPcmBytes - (int)_pcmStream.Length;
                        if (remaining > 0)
                        {
                            int toWrite = Math.Min(recorded, remaining);
                            _pcmStream.Write(slot.Data, 0, toWrite);
                        }
                        if (_pcmStream.Length >= MaxPcmBytes)
                        {
                            capReached = true;
                        }
                    }
                }
            }

            if (requeue && !capReached && hWaveIn != IntPtr.Zero)
            {
                hdr.dwBytesRecorded = 0;
                hdr.dwFlags &= ~WindowInterop.WhdrDone;
                Marshal.StructureToPtr(hdr, slot.HeaderPtr, fDeleteOld: false);

                uint addRes = WindowInterop.waveInAddBuffer(hWaveIn, slot.HeaderPtr, _headerSize);
                if (addRes == WindowInterop.MmsysErrNoError)
                {
                    slot.InQueue = true;
                }
            }
        }

        return capReached;
    }

    private void NotifyMaxDurationReachedOnce()
    {
        if (_maxDurationNotified) return;
        _maxDurationNotified = true;
        var handler = MaxDurationReached;
        if (handler != null)
        {
            ThreadPool.QueueUserWorkItem(_ =>
            {
                try { handler(); } catch { }
            });
        }
    }

    private void CleanupActiveSessionLocked(bool drainFinalBuffers)
    {
        _isRecording = false;

        try { _stopEvent?.Set(); } catch { }

        bool captureThreadExited = true;
        var thread = _captureThread;
        if (thread != null && thread != Thread.CurrentThread)
        {
            if (thread.IsAlive)
            {
                try { captureThreadExited = thread.Join(1500); } catch { captureThreadExited = !thread.IsAlive; }
                if (!captureThreadExited && _hWaveIn != IntPtr.Zero)
                {
                    // Stop/reset hardware to unblock any pending driver wait, then join again.
                    try { _ = WindowInterop.waveInStop(_hWaveIn); } catch { }
                    try { _ = WindowInterop.waveInReset(_hWaveIn); } catch { }
                    try { captureThreadExited = thread.Join(1000); } catch { captureThreadExited = !thread.IsAlive; }
                }
            }
            if (captureThreadExited)
            {
                _captureThread = null;
            }
        }
        else if (thread == Thread.CurrentThread)
        {
            _captureThread = null;
        }

        if (_hWaveIn != IntPtr.Zero)
        {
            try { _ = WindowInterop.waveInStop(_hWaveIn); } catch { }
            try { _ = WindowInterop.waveInReset(_hWaveIn); } catch { }

            if (drainFinalBuffers && captureThreadExited && _slots != null)
            {
                try { _ = DrainCompletedBuffers(_hWaveIn, _slots, requeue: false); } catch { }
            }

            if (_slots != null)
            {
                foreach (var slot in _slots)
                {
                    if (slot != null && slot.IsPrepared && slot.HeaderPtr != IntPtr.Zero)
                    {
                        uint unprepRes = WindowInterop.WavErrStillPlaying;
                        try
                        {
                            unprepRes = WindowInterop.waveInUnprepareHeader(_hWaveIn, slot.HeaderPtr, _headerSize);
                            if (unprepRes == WindowInterop.WavErrStillPlaying)
                            {
                                _ = WindowInterop.waveInReset(_hWaveIn);
                                unprepRes = WindowInterop.waveInUnprepareHeader(_hWaveIn, slot.HeaderPtr, _headerSize);
                            }
                        }
                        catch
                        {
                            unprepRes = WindowInterop.WavErrStillPlaying;
                        }

                        if (unprepRes == WindowInterop.MmsysErrNoError ||
                            unprepRes == WindowInterop.WavErrUnprepared ||
                            unprepRes == WindowInterop.MmsysErrInvalHandle)
                        {
                            slot.IsPrepared = false;
                        }
                    }
                }
            }

            uint closeRes = WindowInterop.WavErrStillPlaying;
            try { closeRes = WindowInterop.waveInClose(_hWaveIn); } catch { }
            if (closeRes == WindowInterop.MmsysErrNoError || closeRes == WindowInterop.MmsysErrInvalHandle)
            {
                _hWaveIn = IntPtr.Zero;
            }
        }

        // Never unpin GCHandles while CaptureLoop is still alive or a header is still prepared by winmm.
        if (_slots != null && captureThreadExited)
        {
            bool allFreed = true;
            foreach (var slot in _slots)
            {
                if (slot == null) continue;
                if (!slot.IsPrepared)
                {
                    try { slot.FreeHandles(); } catch { }
                }
                else
                {
                    allFreed = false;
                }
            }
            if (allFreed)
            {
                _slots = null;
            }
        }

        // Never dispose wait handles while CaptureLoop is still alive or WaveIn still holds CALLBACK_EVENT.
        if (captureThreadExited && _hWaveIn == IntPtr.Zero)
        {
            if (_bufferEvent != null)
            {
                if (_eventHandleRefAdded)
                {
                    try { _bufferEvent.SafeWaitHandle.DangerousRelease(); } catch { }
                    _eventHandleRefAdded = false;
                }
                try { _bufferEvent.Dispose(); } catch { }
                _bufferEvent = null;
            }

            if (_stopEvent != null)
            {
                try { _stopEvent.Dispose(); } catch { }
                _stopEvent = null;
            }
        }

        if (!drainFinalBuffers)
        {
            lock (_pcmLock)
            {
                _pcmStream?.Dispose();
                _pcmStream = null;
            }
        }
    }

    internal static byte[] BuildWav(byte[] pcmBytes)
    {
        int dataLen = pcmBytes.Length;
        using var ms = new MemoryStream(44 + dataLen);
        using var writer = new BinaryWriter(ms, Encoding.ASCII, leaveOpen: true);

        // RIFF chunk descriptor
        writer.Write(Encoding.ASCII.GetBytes("RIFF"));
        writer.Write((uint)(36 + dataLen));
        writer.Write(Encoding.ASCII.GetBytes("WAVE"));

        // fmt sub-chunk (16 bytes for PCM)
        writer.Write(Encoding.ASCII.GetBytes("fmt "));
        writer.Write((uint)16);
        writer.Write((ushort)WindowInterop.WaveFormatPcm);
        writer.Write((ushort)Channels);
        writer.Write((uint)SampleRate);
        writer.Write((uint)ByteRate);
        writer.Write((ushort)BlockAlign);
        writer.Write((ushort)BitsPerSample);

        // data sub-chunk
        writer.Write(Encoding.ASCII.GetBytes("data"));
        writer.Write((uint)dataLen);
        writer.Write(pcmBytes, 0, dataLen);
        writer.Flush();

        return ms.ToArray();
    }

    public void Dispose()
    {
        lock (_lifecycleLock)
        {
            if (_disposed) return;
            _disposed = true;
            CleanupActiveSessionLocked(drainFinalBuffers: false);
        }
    }
}
