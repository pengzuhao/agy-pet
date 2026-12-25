using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using AgyPet.Windows.Models;
using AgyPet.Windows.Services;

namespace AgyPet.Windows.Windows;

public partial class BubbleWindow : Window
{
    private readonly DispatcherTimer _speechDismissTimer;
    private readonly DispatcherTimer _toastDismissTimer;
    private readonly DispatcherTimer _taskDoneFadeTimer;
    private readonly DispatcherTimer _approvalTimer;

    private ApprovalRequest? _activeApproval;
    private DateTimeOffset _approvalDeadline;
    private double _approvalTotalSec = 30.0;

    private Rect _lastPetBounds = new(100, 100, 220, 254);
    private Rect _lastWorkArea = new(0, 0, 1920, 1040);
    private string _bubblePosition = "smart_vertical";
    private bool _petEdgeHidden;
    private bool _petVisible = true;
    private bool _hasDoneTasksOnly;
    private bool _isHovering;
    private int _lastSpeechTtlMs = 5000;
    private string _lastBubbleId = string.Empty;

    public event Action? DismissSpeechRequested;
    public event Action<string, string>? ApprovalDecisionRequested;
    public event Action? AckTasksRequested;

    public BubbleWindow()
    {
        InitializeComponent();

        _speechDismissTimer = new DispatcherTimer();
        _speechDismissTimer.Tick += (_, _) =>
        {
            _speechDismissTimer.Stop();
            if (!_isHovering)
            {
                HideSpeechBubble();
            }
        };

        _toastDismissTimer = new DispatcherTimer();
        _toastDismissTimer.Tick += (_, _) =>
        {
            _toastDismissTimer.Stop();
            ToastBorder.Visibility = Visibility.Collapsed;
            SyncWindowVisibility();
        };

        _taskDoneFadeTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(10) };
        _taskDoneFadeTimer.Tick += (_, _) =>
        {
            _taskDoneFadeTimer.Stop();
            if (_hasDoneTasksOnly)
            {
                TaskPillBorder.Visibility = Visibility.Collapsed;
                _hasDoneTasksOnly = false;
                AckTasksRequested?.Invoke();
                SyncWindowVisibility();
            }
        };

        _approvalTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
        _approvalTimer.Tick += ApprovalTimer_Tick;

        SourceInitialized += (_, _) => WindowInterop.ApplyOverlayStyle(this, noActivate: true);
        MouseEnter += (_, _) =>
        {
            _isHovering = true;
            _speechDismissTimer.Stop();
        };
        MouseLeave += (_, _) =>
        {
            _isHovering = false;
            if (SpeechBubbleBorder.Visibility == Visibility.Visible)
            {
                ScheduleSpeechDismiss(_lastSpeechTtlMs);
            }
        };
    }

    public void SetAntiScreenshare(bool enabled)
    {
        WindowInterop.SetAntiScreenshare(this, enabled);
    }

    public void SetBubbleScale(double scale)
    {
        var clamped = Math.Clamp(scale, 0.6, 2.0);
        BubbleScaleTransform.ScaleX = clamped;
        BubbleScaleTransform.ScaleY = clamped;
        Reposition();
    }

    public void SetBubblePositionMode(string? position)
    {
        _bubblePosition = string.IsNullOrWhiteSpace(position) ? "smart_vertical" : position;
        Reposition();
    }

    public void UpdatePetAnchor(Rect petBoundsDip, Rect workAreaDip, bool isEdgeHidden, bool isPetVisible)
    {
        _lastPetBounds = petBoundsDip;
        _lastWorkArea = workAreaDip;
        _petEdgeHidden = isEdgeHidden;
        _petVisible = isPetVisible;

        if (_petEdgeHidden && _activeApproval == null)
        {
            HideSpeechBubble();
            ToastBorder.Visibility = Visibility.Collapsed;
        }

        SyncWindowVisibility();
        Reposition();
    }

    public void UpdateTaskStatus(List<ActiveSession>? activeSessions, int pendingApprovals, List<CompletedTask>? completedTasks)
    {
        _taskDoneFadeTimer.Stop();
        _hasDoneTasksOnly = false;

        var active = activeSessions ?? new List<ActiveSession>();
        var done = completedTasks ?? new List<CompletedTask>();

        var runningSessions = active.Where(s => !string.Equals(s.Status, "approval", StringComparison.OrdinalIgnoreCase)).ToList();
        var approvalSessions = active.Where(s => string.Equals(s.Status, "approval", StringComparison.OrdinalIgnoreCase)).ToList();
        int running = runningSessions.Count;
        int approvalCount = Math.Max(pendingApprovals, approvalSessions.Count);
        int errorCount = done.Count(d => string.Equals(d.Status, "error", StringComparison.OrdinalIgnoreCase));
        int successDoneCount = done.Count - errorCount;
        int doneCount = done.Count;

        if (running == 0 && approvalCount == 0 && doneCount == 0)
        {
            TaskPillBorder.ToolTip = null;
            TaskPillBorder.Visibility = Visibility.Collapsed;
            SyncWindowVisibility();
            return;
        }

        if (approvalCount > 0)
        {
            if (running == 0 && doneCount == 0)
            {
                TaskPillText.Text = $"🛡️ {approvalCount} 项待审批";
            }
            else
            {
                var parts = new List<string>();
                if (running > 0) parts.Add(doneCount == 0 ? $"⚡ {running} 运行中" : $"⚡ {running}");
                parts.Add($"🛡️ {approvalCount} 待审批");
                if (successDoneCount > 0) parts.Add($"✓ {successDoneCount}");
                if (errorCount > 0) parts.Add($"⚠️ {errorCount}");
                TaskPillText.Text = string.Join(" · ", parts);
            }
            TaskPillBorder.Background = new SolidColorBrush(Color.FromArgb(0xEC, 0x78, 0x35, 0x0F));
            TaskPillBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(0x99, 0xFB, 0xBF, 0x24));
        }
        else if (running > 0)
        {
            var parts = new List<string> { $"⚡ {running} 运行中" };
            if (successDoneCount > 0) parts.Add($"✓ {successDoneCount}");
            if (errorCount > 0) parts.Add($"⚠️ {errorCount}");
            TaskPillText.Text = string.Join(" · ", parts);
            TaskPillBorder.Background = new SolidColorBrush(Color.FromArgb(0xEB, 0x3B, 0x1D, 0x6E));
            TaskPillBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(0x99, 0xC4, 0xB5, 0xFD));
        }
        else if (errorCount > 0 && successDoneCount > 0)
        {
            _hasDoneTasksOnly = true;
            TaskPillText.Text = $"✓ {successDoneCount} · ⚠️ {errorCount}";
            TaskPillBorder.Background = new SolidColorBrush(Color.FromArgb(0xEC, 0x78, 0x35, 0x0F));
            TaskPillBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(0x99, 0xFB, 0xBF, 0x24));
            _taskDoneFadeTimer.Start();
        }
        else if (errorCount > 0)
        {
            _hasDoneTasksOnly = true;
            TaskPillText.Text = errorCount == 1 ? "⚠️ 任务异常" : $"⚠️ {errorCount} 项异常";
            TaskPillBorder.Background = new SolidColorBrush(Color.FromArgb(0xEC, 0x7F, 0x1D, 0x1D));
            TaskPillBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(0x99, 0xFB, 0x71, 0x85));
            _taskDoneFadeTimer.Start();
        }
        else
        {
            _hasDoneTasksOnly = true;
            TaskPillText.Text = doneCount > 1 ? $"✓ {doneCount} 项完成" : "✓ 全部完成";
            TaskPillBorder.Background = new SolidColorBrush(Color.FromArgb(0xEC, 0x06, 0x4E, 0x3B));
            TaskPillBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(0x99, 0x6E, 0xE7, 0xB7));
            _taskDoneFadeTimer.Start();
        }

        var tipLines = new List<string> { $"进行中 {running} · 审批中 {approvalCount} · 已完成 {doneCount}" };
        var shownApprovals = approvalSessions.Take(6).ToList();
        foreach (var s in shownApprovals)
        {
            tipLines.Add($"🛡️ {FormatApprovalTooltipLabel(s)}");
        }
        int remainingApprovals = approvalCount - shownApprovals.Count;
        if (remainingApprovals > 0)
        {
            tipLines.Add(shownApprovals.Count == 0
                ? $"🛡️ 等待审批（共 {approvalCount} 项）"
                : $"🛡️ …及其他 {remainingApprovals} 项");
        }

        var shownRunning = runningSessions.Take(4).ToList();
        foreach (var s in shownRunning)
        {
            var input = CleanTooltipText(s.LastUserInput);
            var tool = CleanTooltipText(s.LastTool);
            var raw = !string.IsNullOrEmpty(input) ? input : (!string.IsNullOrEmpty(tool) ? tool : "处理中");
            tipLines.Add($"⚡ {TruncateTooltipText(raw, 36)}");
        }
        int remainingRunning = running - shownRunning.Count;
        if (remainingRunning > 0)
        {
            tipLines.Add($"⚡ …及其他 {remainingRunning} 项");
        }

        var shownDone = done.Skip(Math.Max(0, done.Count - 3)).Reverse().ToList();
        foreach (var d in shownDone)
        {
            var icon = string.Equals(d.Status, "error", StringComparison.OrdinalIgnoreCase) ? "⚠️" : "✓";
            var summary = CleanTooltipText(d.Summary);
            var raw = !string.IsNullOrEmpty(summary)
                ? summary
                : (string.Equals(d.Status, "error", StringComparison.OrdinalIgnoreCase) ? "任务出错" : "已完成");
            tipLines.Add($"{icon} {TruncateTooltipText(raw, 36)}");
        }
        int remainingDone = doneCount - shownDone.Count;
        if (remainingDone > 0)
        {
            tipLines.Add($"…及其他 {remainingDone} 项");
        }
        TaskPillBorder.ToolTip = string.Join("\n", tipLines);

        TaskPillBorder.Visibility = Visibility.Visible;
        SyncWindowVisibility();
        Reposition();
    }

    private static string CleanTooltipText(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        return string.Join(" ", text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    private static string TruncateTooltipText(string text, int maxLength)
    {
        if (maxLength <= 1 || text.Length <= maxLength) return text;
        return text[..(maxLength - 1)] + "…";
    }

    private static string FormatApprovalTooltipLabel(ActiveSession session)
    {
        var title = CleanTooltipText(session.LastUserInput);
        var summary = CleanTooltipText(session.ApprovalSummary);
        var tool = CleanTooltipText(session.LastTool);

        if (!string.IsNullOrEmpty(title) && !string.IsNullOrEmpty(summary))
        {
            if (string.Equals(title, summary, StringComparison.OrdinalIgnoreCase))
            {
                return TruncateTooltipText(summary, 42);
            }
            return $"{TruncateTooltipText(title, 18)} · {TruncateTooltipText(summary, 24)}";
        }
        if (!string.IsNullOrEmpty(summary))
        {
            return TruncateTooltipText(summary, 42);
        }
        if (!string.IsNullOrEmpty(title) && !string.IsNullOrEmpty(tool))
        {
            return $"{TruncateTooltipText(title, 18)} · {TruncateTooltipText(tool, 24)}";
        }
        if (!string.IsNullOrEmpty(title))
        {
            return TruncateTooltipText(title, 42);
        }
        if (!string.IsNullOrEmpty(tool))
        {
            return TruncateTooltipText(tool, 42);
        }
        return "等待审批";
    }

    public void ShowSpeechBubble(BubblePayload bubble)
    {
        if (_petEdgeHidden || !_petVisible) return;
        if (_activeApproval != null) return; // Never cover an active approval card.

        var text = (bubble.Text ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(text)) return;

        if (!string.IsNullOrEmpty(bubble.Id) &&
            bubble.Id == _lastBubbleId &&
            SpeechBubbleBorder.Visibility == Visibility.Visible &&
            SpeechText.Text == text)
        {
            return;
        }

        _lastBubbleId = bubble.Id;
        ToastBorder.Visibility = Visibility.Collapsed;
        _toastDismissTimer.Stop();

        SpeechText.Text = text;
        SpeechBubbleBorder.Visibility = Visibility.Visible;
        _lastSpeechTtlMs = Math.Clamp(bubble.TtlMs > 0 ? bubble.TtlMs : 5000, 2200, 30000);
        ScheduleSpeechDismiss(_lastSpeechTtlMs);

        SyncWindowVisibility();
        Reposition();
    }

    public void HideSpeechBubble()
    {
        _speechDismissTimer.Stop();
        SpeechBubbleBorder.Visibility = Visibility.Collapsed;
        SyncWindowVisibility();
        Reposition();
    }

    public void ShowToast(string message, int durationMs = 1800)
    {
        if (_petEdgeHidden || !_petVisible || _activeApproval != null) return;
        var text = (message ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(text)) return;

        SpeechBubbleBorder.Visibility = Visibility.Collapsed;
        _speechDismissTimer.Stop();

        ToastText.Text = text;
        ToastBorder.Visibility = Visibility.Visible;

        _toastDismissTimer.Stop();
        _toastDismissTimer.Interval = TimeSpan.FromMilliseconds(Math.Clamp(durationMs, 800, 8000));
        _toastDismissTimer.Start();

        SyncWindowVisibility();
        Reposition();
    }

    public void ShowApproval(ApprovalRequest request)
    {
        _activeApproval = request;
        _approvalTotalSec = Math.Max(5.0, request.TimeoutSec > 0 ? request.TimeoutSec : 30);
        _approvalDeadline = DateTimeOffset.UtcNow.AddSeconds(_approvalTotalSec);

        _speechDismissTimer.Stop();
        _toastDismissTimer.Stop();
        SpeechBubbleBorder.Visibility = Visibility.Collapsed;
        ToastBorder.Visibility = Visibility.Collapsed;

        var agentPrefix = string.IsNullOrWhiteSpace(request.AgentName) ? string.Empty : $"[{request.AgentName}] ";
        var tool = string.IsNullOrWhiteSpace(request.ToolName) ? "command" : request.ToolName;
        ApprovalBadgeText.Text = $"🛡️ {agentPrefix}高风险审批 · {tool}";
        ApprovalSummaryText.Text = string.IsNullOrWhiteSpace(request.Summary)
            ? "请确认是否执行以下高风险操作"
            : request.Summary;
        ApprovalCommandText.Text = string.IsNullOrWhiteSpace(request.Command)
            ? "(无命令详情)"
            : request.Command;

        ApprovalCardBorder.Visibility = Visibility.Visible;
        UpdateApprovalCountdownUI();
        _approvalTimer.Start();

        SyncWindowVisibility();
        Reposition();
    }

    public void ResolveApproval(string requestId)
    {
        if (_activeApproval == null) return;
        if (string.IsNullOrEmpty(requestId) || string.Equals(_activeApproval.RequestId, requestId, StringComparison.Ordinal))
        {
            ClearApproval();
        }
    }

    private void ClearApproval()
    {
        _approvalTimer.Stop();
        _activeApproval = null;
        ApprovalCardBorder.Visibility = Visibility.Collapsed;
        SyncWindowVisibility();
        Reposition();
    }

    private void ApprovalTimer_Tick(object? sender, EventArgs e)
    {
        if (_activeApproval == null)
        {
            _approvalTimer.Stop();
            return;
        }

        double remaining = (_approvalDeadline - DateTimeOffset.UtcNow).TotalSeconds;
        if (remaining <= 0)
        {
            var reqId = _activeApproval.RequestId;
            ClearApproval();
            ApprovalDecisionRequested?.Invoke(reqId, "ask");
            return;
        }

        UpdateApprovalCountdownUI();
    }

    private void UpdateApprovalCountdownUI()
    {
        double remaining = Math.Max(0.0, (_approvalDeadline - DateTimeOffset.UtcNow).TotalSeconds);
        double ratio = Math.Clamp(remaining / Math.Max(1.0, _approvalTotalSec), 0.0, 1.0);
        ApprovalCountdownText.Text = $"{(int)Math.Ceiling(remaining)}s";

        double trackWidth = ApprovalProgressTrack.ActualWidth > 10 ? ApprovalProgressTrack.ActualWidth : 318.0;
        ApprovalProgressFill.Width = Math.Max(0.0, trackWidth * ratio);
    }

    private void ScheduleSpeechDismiss(int ttlMs)
    {
        _speechDismissTimer.Stop();
        _speechDismissTimer.Interval = TimeSpan.FromMilliseconds(Math.Max(2000, ttlMs));
        if (!_isHovering)
        {
            _speechDismissTimer.Start();
        }
    }

    private bool HasVisibleContent =>
        TaskPillBorder.Visibility == Visibility.Visible ||
        SpeechBubbleBorder.Visibility == Visibility.Visible ||
        ApprovalCardBorder.Visibility == Visibility.Visible ||
        ToastBorder.Visibility == Visibility.Visible;

    private void SyncWindowVisibility()
    {
        if (!_petVisible && _activeApproval == null)
        {
            if (IsVisible) Hide();
            return;
        }

        if (HasVisibleContent)
        {
            if (!IsVisible) Show();
        }
        else
        {
            if (IsVisible) Hide();
        }
    }

    private void Reposition()
    {
        if (!HasVisibleContent) return;

        Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        UpdateLayout();

        double w = ActualWidth > 1 ? ActualWidth : DesiredSize.Width;
        double h = ActualHeight > 1 ? ActualHeight : DesiredSize.Height;
        if (w < 10) w = 180;
        if (h < 10) h = 48;

        const double gap = 6.0;
        var wa = _lastWorkArea;
        var pet = _lastPetBounds;

        double targetX;
        double targetY;

        if (string.Equals(_bubblePosition, "smart_side", StringComparison.OrdinalIgnoreCase))
        {
            bool preferLeft = (pet.Left - wa.Left) > (wa.Right - pet.Right);
            targetX = preferLeft ? (pet.Left - w - gap) : (pet.Right + gap);
            if (targetX < wa.Left + 6) targetX = pet.Right + gap;
            if (targetX + w > wa.Right - 6) targetX = pet.Left - w - gap;
            targetY = pet.Top + Math.Max(0, (pet.Height - h) * 0.25);
        }
        else
        {
            targetX = pet.Left + (pet.Width - w) * 0.5;
            bool placeBelow = string.Equals(_bubblePosition, "bottom", StringComparison.OrdinalIgnoreCase) ||
                              (!string.Equals(_bubblePosition, "top", StringComparison.OrdinalIgnoreCase) &&
                               pet.Top - h - gap < wa.Top + 6);

            targetY = placeBelow ? (pet.Bottom + gap) : (pet.Top - h - gap);
        }

        double clampedX = Math.Clamp(targetX, wa.Left + 6, Math.Max(wa.Left + 6, wa.Right - w - 6));
        double clampedY = Math.Clamp(targetY, wa.Top + 6, Math.Max(wa.Top + 6, wa.Bottom - h - 6));

        Left = Math.Round(clampedX);
        Top = Math.Round(clampedY);
    }

    private void SpeechClose_Click(object sender, RoutedEventArgs e)
    {
        HideSpeechBubble();
        DismissSpeechRequested?.Invoke();
    }

    private void ApprovalAllow_Click(object sender, RoutedEventArgs e)
    {
        if (_activeApproval == null) return;
        var id = _activeApproval.RequestId;
        ClearApproval();
        ApprovalDecisionRequested?.Invoke(id, "allow");
    }

    private void ApprovalDeny_Click(object sender, RoutedEventArgs e)
    {
        if (_activeApproval == null) return;
        var id = _activeApproval.RequestId;
        ClearApproval();
        ApprovalDecisionRequested?.Invoke(id, "deny");
    }

    private void ApprovalIde_Click(object sender, RoutedEventArgs e)
    {
        if (_activeApproval == null) return;
        var id = _activeApproval.RequestId;
        ClearApproval();
        ApprovalDecisionRequested?.Invoke(id, "ask");
    }

    private void TaskPill_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_hasDoneTasksOnly)
        {
            _taskDoneFadeTimer.Stop();
            _hasDoneTasksOnly = false;
            TaskPillBorder.Visibility = Visibility.Collapsed;
            AckTasksRequested?.Invoke();
            SyncWindowVisibility();
        }
    }
}
