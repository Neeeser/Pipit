using Avalonia.Controls.Primitives;
using Avalonia.Input;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private Meeting? visible;
    private enum View { Transcript, Summary, Notes }
    private View activeTab;
    private ContentControl detailBody = new();
    private readonly Dictionary<View, Button> detailTabs = [];
    private readonly DispatcherTimer autosave = new() { Interval = TimeSpan.FromMilliseconds(420) };
    private TextBox? editor;
    private TextBlock? saved;
    private string original = "";
    private Meeting? writing;
    private View writingTab;
    private int editingPart;
    private bool generating;
    private Button? generateButton;
    private bool damagedTranscript;
    private List<Part> parts = [];
    private List<Line> lines = [];
    private double[] lastEnd = [];
    private sealed record Part(Meeting Meeting, double Start, int Number);
    private sealed record Line(Part Part, TranscriptTurn Turn)
    {
        public string Speaker => Part.Number > 0 && (Turn.Speaker.StartsWith("Speaker ", StringComparison.Ordinal) ||
            Turn.Speaker == "Unattributed") ? $"{Turn.Speaker}, part {Part.Number}" : Turn.Speaker;
        public TranscriptTurn ForDisplay() => Turn with { Speaker = Speaker };
        public double Start => Part.Start + Turn.Start;
        public double End => Part.Start + Turn.End;
    }

    private bool SavePendingNotes()
    {
        autosave.Stop();
        if (editor == null || writing == null || (editor.Text ?? "") == original) return true;
        try
        {
            string next = editor.Text ?? "";
            if (writingTab == View.Notes) archive.SaveNotes(writing, next);
            else archive.SaveSummary(writing, next);
            original = next;
            if (saved != null) saved.Text = "Saved";
            return true;
        }
        catch (Exception error)
        {
            Engine.Diagnostics.Record(profile, "notes", error);
            if (saved != null) saved.Text = "Couldn’t save";
            Notice("Pipit couldn’t save your changes. Copy the text before you leave, then check the meeting folder.", true);
            return false;
        }
    }

    private void EndEditing()
    {
        autosave.Stop();
        editor = null;
        generateButton = null;
        writing = null;
        saved = null;
        visibleLines = null;
        backToPlaying = null;
        highlight = null;
    }

    private bool LeaveDetail()
    {
        if (!SavePendingNotes()) return false;
        EndEditing();
        StopPlayer();
        canPlay = false;
        visible = null;
        lines = [];
        parts = [];
        return true;
    }

    private void Present(Meeting m, bool changed)
    {
        Do(() =>
        {
            chosen = m.Id;
            visible = m;
            if (changed) { activeTab = View.Transcript; editingPart = 0; playhead = 0; follow = true; }
            detail.Content = null;
            double offset = 0;
            damagedTranscript = false;
            var recordings = archive.Recordings(m);
            foreach (var recording in recordings)
            {
                var part = new Part(recording, offset, recordings.Count > 1 ? parts.Count + 1 : 0);
                parts.Add(part);
                try { lines.AddRange(archive.ReadTranscript(recording).Select(turn => new Line(part, turn))); }
                catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException
                    or System.Text.Json.JsonException or FormatException or InvalidOperationException)
                {
                    Engine.Diagnostics.Record(profile, "archive", error);
                    damagedTranscript = true;
                }
                offset += recording.DurationSeconds;
            }
            lines.Sort((a, b) => a.Start.CompareTo(b.Start));
            lastEnd = new double[lines.Count];
            for (int n = 0; n < lines.Count; n++)
                lastEnd[n] = Math.Max(lines[n].End, n == 0 ? 0 : lastEnd[n - 1]);
            editingPart = Math.Clamp(editingPart, 0, parts.Count - 1);
            detailBody = new ContentControl();
            var header = MeetingHeader(m, offset);
            var player = BuildPlayer(offset);
            detail.Content = Rows("Auto,*,Auto", header, detailBody, player);
            SelectTab(activeTab);
            if (damagedTranscript)
                Notice("Pipit couldn’t read part of this transcript. Check the meeting folder or transcribe the recording again.", true);
        }, "archive");
    }

    private void SelectTab(View view) => Do(() =>
    {
        if (visible == null || !SavePendingNotes()) return;
        EndEditing();
        activeTab = view;
        foreach (var (key, tab) in detailTabs) tab.Classes.Set("picked", key == view);
        detailBody.Content = activeTab == View.Transcript ? TranscriptView() : DocumentView();
        if (activeTab == View.Transcript && playhead > 0) FollowSpeech();
    }, "archive");

    private async Task CopyText()
    {
        string text = activeTab == View.Transcript ? MeetingProcessor.TranscriptText(lines.Select(l => l.ForDisplay())) : editor?.Text ?? "";
        if (string.IsNullOrWhiteSpace(text)) { Notice("There’s no text to copy yet."); return; }
        if (Clipboard == null) throw new InvalidOperationException();
        await Clipboard.SetTextAsync(text);
        Notice($"{activeTab} copied.");
    }

    private void OnSaveTimer(object? sender, EventArgs args) => SavePendingNotes();

    private Control DocumentView()
    {
        var m = parts[editingPart].Meeting;
        writing = m;
        writingTab = activeTab;
        bool summary = activeTab == View.Summary;
        original = summary ? archive.ReadSummary(m) : archive.ReadNotes(m);
        var status = saved = Label("", 12, "Dim");
        var input = editor = Field(summary ? "Add a summary" : "Write notes for this meeting", original);
        input.IsReadOnly = !editable;
        input.AcceptsReturn = true;
        input.TextWrapping = TextWrapping.Wrap;
        input.FontSize = 14;
        input.BorderThickness = new Thickness(0);
        input.VerticalContentAlignment = VerticalAlignment.Top;
        input.Padding = new Thickness(8);
        ScrollViewer.SetVerticalScrollBarVisibility(input, ScrollBarVisibility.Auto);
        autosave.Tick -= OnSaveTimer;
        autosave.Tick += OnSaveTimer;
        input.TextChanged += (_, _) =>
        {
            if (!ReferenceEquals(input, editor) || (input.Text ?? "") == original) return;
            status.Text = "Saving…";
            autosave.Stop();
            autosave.Start();
        };
        Control picker = new Panel();
        if (parts.Count > 1)
        {
            var options = Choice("Recording", parts.Select((part, i) => $"{i + 1}. {part.Meeting.Title}"), editingPart);
            options.SelectionChanged += (_, _) =>
            {
                if (options.SelectedIndex < 0 || !SavePendingNotes()) return;
                editingPart = options.SelectedIndex;
                SelectTab(activeTab);
            };
            picker = options;
        }
        var actions = Row(10, status);
        if (summary && editable)
        {
            if (prefs.SummaryProvider == SummaryProvider.Disabled)
                actions.Children.Add(Btn("Set up summaries", () => ShowSettings("Summaries")));
            else
            {
                var generate = generateButton = Btn(generating ? "Writing…" : "Generate summary", () => Run(() => Generate(m, false), "summary"), "primary");
                generate.IsEnabled = !damagedTranscript && !generating && lines.Any(l => l.Part.Meeting.Id == m.Id);
                actions.Children.Add(generate);
            }
        }
        return Box(Rows("Auto,*", Columns("*,Auto", picker, actions), input), new Thickness(20, 16));
    }

    private async Task Generate(Meeting m, bool titleOnly)
    {
        if (generating || busy || !editable || damagedTranscript || !SavePendingNotes()) return;
        var selected = visible;
        var settings = prefs;
        var owner = archive;
        string previous = titleOnly ? "" : owner.ReadSummary(m);
        bool Applicable()
        {
            if (quitting || !ReferenceEquals(visible, selected) || owner != archive || prefs != settings ||
                !parts.Any(p => p.Meeting.Id == m.Id)) return false;
            if (titleOnly) return true;
            if (writing?.Id == m.Id && writingTab == View.Summary && !SavePendingNotes()) return false;
            if (owner.ReadSummary(m) == previous) return true;
            Notice("Your summary changed while Pipit was writing. Generate it again if you want a new suggestion.");
            return false;
        }
        if (settings.SummaryProvider == SummaryProvider.Disabled) { ShowSettings("Summaries"); return; }
        var target = Summaries.Endpoint(settings).Host;
        string text = MeetingProcessor.TranscriptText(lines.Where(l => titleOnly || l.Part.Meeting.Id == m.Id).Select(l => l.ForDisplay()));
        if (string.IsNullOrWhiteSpace(text)) { Notice("Wait for a transcript first."); return; }
        string purpose = titleOnly ? "suggest a meeting title" : "write a summary";
        if (!await Confirm("Use this transcript?", $"Pipit will send the transcript to {target} to {purpose}. You can review the result before saving.", "Continue")) return;
        if (generating || busy || !Applicable()) return;
        generating = true;
        if (generateButton != null)
        {
            generateButton.Content = titleOnly ? "Suggesting a title…" : "Writing…";
            generateButton.IsEnabled = false;
        }
        try
        {
            Notice(titleOnly ? "Suggesting a title…" : "Writing a summary…");
            var output = await summaries.GenerateAsync(settings, text, titleOnly, closing.Token);
            if (!Applicable()) return;
            if (!IsVisible) Reveal();
            if (titleOnly)
            {
                var title = await Prompt("Suggested title", "Meeting title", output, "Rename");
                if (title != null && Applicable()) ApplyTitle(m, title);
                return;
            }
            if (await Dialog("Suggested summary", Stack(12, Hint(m.Title),
                new SelectableTextBlock { Text = output, TextWrapping = TextWrapping.Wrap }),
                "Replace summary") && Applicable())
            {
                archive.SaveSummary(m, output);
                if (writing?.Id == m.Id && activeTab == View.Summary) SelectTab(View.Summary);
                Notice("Summary saved.");
            }
        }
        finally
        {
            generating = false;
            if (!quitting && generateButton != null && writing != null)
            {
                generateButton.Content = "Generate summary";
                generateButton.NameControl("Generate summary");
                generateButton.IsEnabled = !damagedTranscript && lines.Any(line => line.Part.Meeting.Id == writing.Id);
            }
        }
    }
}
