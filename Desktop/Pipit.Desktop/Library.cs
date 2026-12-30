using Avalonia.Controls.Templates;
using Avalonia.Input;

namespace Pipit.Desktop;

public sealed partial class MainWindow
{
    private TextBox search = new();
    private ContentControl collection = new(), detail = new();
    private Button folderFilter = new();
    private TextBlock totals = new();
    private string? filter, personFilter, sourceFilter;
    private bool archived, showFolders;
    private CancellationTokenSource? pendingSearch;
    private readonly DispatcherTimer typing = new() { Interval = TimeSpan.FromMilliseconds(220) };
    private Border sidebar = new();
    private Grid split = new();
    private Button collapse = new();
    private GridLength sidebarWidth = new(30, GridUnitType.Star);

    private void OpenLibrary() => Shell(false);
    private void OpenPeople() => Shell(true);

    private void AllMeetings()
    {
        filter = personFilter = sourceFilter = null;
        archived = false;
        OpenLibrary();
    }

    private void Shell(bool people, bool folders = false)
    {
        if (!LeaveDetail()) return;
        typing.Stop();
        typing.Tick -= SearchChanged;
        typing.Tick += SearchChanged;
        section = people ? Section.People : Section.Meetings;
        showFolders = folders;
        var heading = Label(people ? "People" : folders ? "Folders" : "Meetings", 15, weight: FontWeight.SemiBold);
        var meetingsTab = Tool("Meetings", "list", AllMeetings);
        var foldersTab = Tool("Folders", "folder", () => Shell(false, true));
        var peopleTab = Tool("People", "people", OpenPeople);
        meetingsTab.Classes.Set("picked", !people && !folders);
        foldersTab.Classes.Set("picked", folders);
        peopleTab.Classes.Set("selected", people);
        folderFilter = Tool("Filter meetings", "filter", FilterMenu);
        folderFilter.Classes.Set("selected", filter != null || archived || sourceFilter != null || personFilter != null);
        var tools = Row(4, peopleTab);
        if (folders) tools.Children.Add(Tool("New folder", "add", () => Run(CreateFolder, "archive")));
        else if (!people) tools.Children.Add(folderFilter);
        tools.Children.Add(Group(meetingsTab, foldersTab));
        var nav = Columns("*,Auto", heading, tools);
        nav.Height = 52;
        search = Field(people ? "Search people" : folders ? "Search folders" : "Search meetings");
        search.InnerLeftContent = Box(Glyph("search", size: 15), new Thickness(9, 0, 0, 0));
        search.Watermark = "Search";
        search.MinHeight = 32;
        search.Padding = new Thickness(7, 5);
        search.FontSize = 13;
        search.TextChanged += (sender, _) =>
        {
            if (sender != search) return;
            pendingSearch?.Cancel();
            typing.Stop();
            typing.Start();
        };
        collection = new ContentControl();
        detail = new ContentControl();
        var header = Stack(0, nav, search);
        if (!people && !folders && (filter != null || archived || personFilter != null || sourceFilter != null))
        {
            var badge = Columns("*,Auto", Label(FilterName(), 12, "Blue", FontWeight.Medium),
                Tool("Clear filter", "close", AllMeetings));
            header.Children.Add(Box(badge, new Thickness(7, 3, 0, 0)));
        }
        record = Btn("Record", () => Run(RecordDialog, "capture"), "flat tool");
        record.Content = Row(5, Glyph("record", "Red", 16), Label("Record", 12, "Blue", FontWeight.Medium));
        record.IsEnabled = !recorder.Running && !recorder.Starting;
        var import = Tool("Import", "import", () => Run(Import, "import"), "Blue");
        ToolTip.SetTip(import, "Import recording");
        totals = Label("", 11.5, "Dim");
        var actions = Stack(2);
        if (prefs.Automatic && !OperatingSystem.IsMacOS())
        {
            var auto = Btn("", () => { }, "flat tool");
            void State()
            {
                string label = recorder.PausedDetection ? "Resume automatic recording" : "Pause automatic recording";
                auto.NameControl(label);
                auto.Content = Row(6, Glyph(recorder.PausedDetection ? "play" : "pause", "Dim", 13), Label(label, 12, "Dim"));
            }
            State();
            auto.Click += (_, _) => { recorder.PausedDetection = !recorder.PausedDetection; State(); };
            actions.Children.Add(auto);
        }
        actions.Children.Add(Columns("Auto,*,Auto", Tool("Settings", "settings", () => ShowSettings()),
            Box(totals, new Thickness(3, 0)), Row(1, record, import)));
        var side = Rows("Auto,*,Auto", Box(header, new Thickness(10, 0, 10, 10)), collection,
            Box(actions, new Thickness(7, 10, 8, 10), border: new Thickness(0, 1, 0, 0)));
        sidebar = Box(side, background: "Side", border: new Thickness(0, 0, 1, 0));
        var divider = new GridSplitter { Width = 5, Background = Brushes.Transparent, ResizeDirection = GridResizeDirection.Columns,
            HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 0, -2, 0) };
        split = Columns("30*,70*", sidebar, detail);
        split.ColumnDefinitions[0].MinWidth = 246;
        split.ColumnDefinitions[0].MaxWidth = 355;
        split.ColumnDefinitions[1].MinWidth = 505;
        // Let the splitter straddle the hairline without taking room from the list.
        split.Children.Add(divider);
        divider.ResizeBehavior = GridResizeBehavior.CurrentAndNext;
        page.Content = split;
        if (people) RefreshPeople(); else Reload(chosen);
    }

    private void ShowSidebar(bool show)
    {
        if (sidebar.IsVisible == show || split.ColumnDefinitions.Count < 2) return;
        var first = split.ColumnDefinitions[0];
        if (!show) sidebarWidth = first.Width;
        first.MinWidth = show ? 246 : 0;
        first.Width = show ? sidebarWidth : new GridLength(0);
        sidebar.IsVisible = split.Children.OfType<GridSplitter>().Single().IsVisible = show;
        var text = show ? "Hide meetings" : "Show meetings";
        collapse.NameControl(text);
        ToolTip.SetTip(collapse, text);
    }

    private void SearchChanged(object? sender, EventArgs args)
    {
        typing.Stop();
        if (section == Section.Meetings) Reload(chosen);
        if (section == Section.People) RefreshPeople();
    }

    private string FilterName() => personFilter ?? (archived ? "Archived" : filter ??
        (sourceFilter == null ? "All meetings" : SourceName(sourceFilter)));

    private void FilterMenu() => Do(() =>
    {
        void Select(string? source = null, bool hidden = false)
        {
            personFilter = filter = null;
            sourceFilter = source;
            archived = hidden;
            OpenLibrary();
        }
        var entries = new List<(string, Action)> { ("All meetings", AllMeetings) };
        foreach (var source in resultSources)
            entries.Add((SourceName(source), () => Select(source)));
        entries.Add(("Archived", () => Select(null, true)));
        Menu(folderFilter, [.. entries]);
    }, "archive");

    private string[] resultSources = [];

    private void FolderResults(IReadOnlyList<string> folders, List<Meeting> meetings, string? query)
    {
        var rows = Stack(2);
        var matches = folders.Where(f => string.IsNullOrEmpty(query) || f.Contains(query, StringComparison.CurrentCultureIgnoreCase)).ToList();
        void Item(string title, int count, Action open)
        {
            var row = Btn(title, open, "flat");
            row.Content = Columns("27,*,Auto", Glyph("folder", "Blue"), Label(title, 13), Label(count.ToString(), 12, "Dim"));
            row.HorizontalContentAlignment = row.HorizontalAlignment = HorizontalAlignment.Stretch;
            rows.Children.Add(row);
        }
        Item("All meetings", meetings.Count, AllMeetings);
        foreach (var folder in matches)
            Item(folder, meetings.Count(m => m.Folder == folder), () =>
            {
                filter = folder;
                sourceFilter = personFilter = null;
                archived = false;
                OpenLibrary();
            });
        if (matches.Count == 0) rows.Children.Add(Box(Hint(folders.Count == 0
            ? "Create a folder to group related meetings." : "No matching folders."), new Thickness(10)));
        totals.Text = matches.Count == 1 ? "1 folder" : $"{matches.Count} folders";
        collection.Content = new ScrollViewer { Content = Box(rows, new Thickness(7, 4)) };
    }

    private async Task CreateFolder()
    {
        if (await Prompt("New folder", "Folder name", "", "Create") is not string folder) return;
        archive.CreateFolder(folder);
        archived = false;
        personFilter = sourceFilter = null;
        filter = folder;
        OpenLibrary();
    }

    private void Search(Func<CancellationToken, Task> query) => Run(async () =>
    {
        // Stop reading obsolete transcripts so a queued recording can acquire the archive lock.
        pendingSearch?.Cancel();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(closing.Token);
        pendingSearch = request;
        try { await query(request.Token); }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { }
        finally { if (pendingSearch == request) pendingSearch = null; }
    }, "archive");

    private void Reload(string? selected)
    {
        string? query = search.Text?.Trim(), folder = filter, person = personFilter;
        bool hidden = archived, folders = showFolders;
        string? source = sourceFilter;
        var library = archive;
        Search(async ct =>
        {
            var (result, sources, names) = await Task.Run(() =>
            {
                var ids = person == null ? null : library.People(cancellationToken: ct).FirstOrDefault(p => p.Name == person)?.MeetingIds;
                var all = library.List(folders ? null : query, hidden && !folders, cancellationToken: ct);
                var result = all.Where(m => folders || (m.IsArchived == hidden && (folder == null || m.Folder == folder) &&
                    (source == null || m.Source == source) && (person == null || ids?.Contains(m.Id) == true))).ToList();
                return (result, all.Select(m => m.Source).Distinct().OrderBy(SourceName).ToArray(), folders ? library.Folders() : null);
            }, ct);
            if (ct.IsCancellationRequested || section != Section.Meetings || library != archive) return;
            resultSources = sources;
            ShowResults(result, selected, !folders && !string.IsNullOrEmpty(query));
            if (names != null) FolderResults(names, result, query);
        });
    }

    private void ShowResults(List<Meeting> results, string? selected, bool searching)
    {
        totals.Text = Count(results.Count) + " · " + Duration(results.Sum(m => m.DurationSeconds));
        ToolTip.SetTip(totals, totals.Text);
        var displayed = results.Find(m => m.Id == selected) ?? results.FirstOrDefault();
        if (displayed == null)
        {
            if (!LeaveDetail()) return;
            ShowSidebar(true);
            chosen = null;
            collection.Content = Box(Hint(searching ? "No matching meetings." : "No meetings here yet."), new Thickness(22, 8));
            detail.Content = searching || filter != null || personFilter != null || sourceFilter != null || archived
                ? Empty(searching ? "No results" : "No meetings here", searching ? "Try a different search." : "Choose All meetings to browse your library.",
                    Btn("All meetings", AllMeetings))
                : Empty("Your first meeting", "Record a call or import an audio file. You can search your meetings by title, person or transcript.",
                    Row(10, Btn("New recording", () => Run(RecordDialog, "capture"), "primary", "record"),
                        Btn("Import audio", () => Run(Import, "import"), "", "import")));
            return;
        }

        string? previousDay = null;
        var entries = results.Select(m =>
        {
            var day = m.StartedAt.LocalDateTime.ToString("MMMM yyyy");
            var entry = new LibraryRow(m, day == previousDay ? null : day);
            previousDay = day;
            return entry;
        }).ToList();
        var list = new ListBox
        {
            Background = Brushes.Transparent, BorderThickness = new Thickness(0), Padding = new Thickness(6, 0),
            ItemsSource = entries, ItemTemplate = new FuncDataTemplate<LibraryRow>((entry, _) => entry == null ? null : MeetingRow(entry)),
            SelectedIndex = results.IndexOf(displayed), AutoScrollToSelectedItem = false
        };
        list.Classes.AddRange(["meetings", "library"]);
        list.SelectionChanged += (_, _) =>
        {
            if (list.SelectedItem is not LibraryRow row || row.Meeting.Id == chosen || section != Section.Meetings) return;
            if (LeaveDetail()) Present(row.Meeting, true);
            else list.SelectedIndex = results.FindIndex(m => m.Id == chosen);
        };
        collection.Content = list;
        if (displayed.Id != chosen || detail.Content == null || visible?.State != displayed.State ||
            visible?.Directory != displayed.Directory || visible?.Title != displayed.Title ||
            visible?.DurationSeconds != displayed.DurationSeconds)
        {
            if (LeaveDetail()) Present(displayed, displayed.Id != chosen);
        }
        if (selected != null && displayed.Id == selected)
            Dispatcher.UIThread.Post(() => list.ScrollIntoView(list.SelectedIndex), DispatcherPriority.Loaded);
    }

    private sealed record LibraryRow(Meeting Meeting, string? Day);
    private static Control MeetingRow(LibraryRow entry)
    {
        var m = entry.Meeting;
        var title = Label(m.Title, 13.4, "Ink", FontWeight.Medium);
        title.Classes.Add("entryTitle");
        string status = m.State switch
        {
            "complete" => Duration(m.DurationSeconds), "recording" => "Recording", "failed" => "Retry",
            "audio_safe" => "Saved", _ => "Processing"
        };
        var group = Stack(0);
        if (entry.Day != null)
            group.Children.Add(Box(Label(entry.Day, 12, "Dim", FontWeight.SemiBold), new Thickness(6, 7, 0, 5)));
        var meta = Label($"{m.StartedAt.LocalDateTime:MMM d · h:mm tt} · {status}", 11.5,
            m.State is "failed" or "recording" ? "Red" : "Dim");
        var participants = Row(-3);
        foreach (var name in m.Participants.Take(3)) participants.Children.Add(Monogram(name, 16, participants.Children.Count + 1));
        var row = Box(Columns("36,*", SourceIcon(m.Source), Stack(3, title, Columns("*,Auto", meta, participants))),
            new Thickness(7, 6), radius: 8);
        row.Classes.Add("entry");
        row.NameControl($"{m.Title}, {SourceName(m.Source)}, {meta.Text}");
        ToolTip.SetTip(row, $"{m.Title} · {SourceName(m.Source)}" + (m.Folder == null ? "" : $" · {m.Folder}"));
        group.Children.Add(row);
        return group;
    }

    private static Control Empty(string title, string text, Control? action = null)
    {
        var message = Hint(text);
        message.TextAlignment = TextAlignment.Center;
        var label = Heading(title, 26);
        label.TextAlignment = TextAlignment.Center;
        var body = Stack(15, Logo(109), label, message);
        if (action != null)
        {
            action.HorizontalAlignment = HorizontalAlignment.Center;
            body.Children.Add(Box(action, new Thickness(0, 8)));
        }
        body.MaxWidth = 415;
        body.VerticalAlignment = VerticalAlignment.Center;
        body.HorizontalAlignment = HorizontalAlignment.Center;
        return Box(body, new Thickness(30));
    }

    private void RefreshPeople()
    {
        string query = search.Text?.Trim() ?? "";
        Search(async ct =>
        {
            var library = archive;
            var (people, meetings) = await Task.Run(() =>
            {
                var stored = library.People(cancellationToken: ct);
                var names = stored.Select(p => p.Name).ToHashSet(StringComparer.OrdinalIgnoreCase);
                var voices = speech.KnownVoices.Where(n => !names.Contains(n)).Select(n => new Person(n, 0, default, []));
                var result = stored.Concat(voices).Where(p => p.Name.Contains(query, StringComparison.CurrentCultureIgnoreCase))
                    .OrderBy(p => p.Name, StringComparer.CurrentCultureIgnoreCase).ToList();
                return (result, library.List(cancellationToken: ct));
            }, ct);
            if (ct.IsCancellationRequested || section != Section.People || library != archive) return;
            totals.Text = people.Count == 1 ? "1 person" : $"{people.Count} people";
            var list = new ListBox
            {
                ItemsSource = people, ItemTemplate = new FuncDataTemplate<Person>((p, _) => p == null ? null :
                    Columns("Auto,*", Box(Avatar(p.Name), new Thickness(0, 0, 10, 0)),
                        Stack(4, Label(p.Name, 15, weight: FontWeight.Medium), Hint(Count(p.MeetingCount))))),
                Background = Brushes.Transparent, BorderThickness = default, Padding = new Thickness(9, 4)
            };
            list.Classes.Add("meetings");
            list.SelectionChanged += (_, _) => { if (list.SelectedItem is Person person) ShowPerson(person, meetings); };
            collection.Content = list;
            if (people.Count > 0) list.SelectedIndex = 0;
            else detail.Content = Empty("People", query.Length == 0 ? "Name a speaker in a transcript to find their meetings here." : "Try a different name.");
        });
    }

    private static string Count(int number) => number == 1 ? "1 meeting" : $"{number} meetings";

    private static Border Avatar(string name)
    {
        var letters = string.Concat(name.Split(' ', StringSplitOptions.RemoveEmptyEntries).Take(2)
            .Select(w => System.Globalization.StringInfo.GetNextTextElement(w).ToUpperInvariant()));
        string[] palette = ["#245BA9", "#91611F", "#127366", "#78509C", "#AA465B", "#305D75"];
        int index = name.Aggregate(0, (n, c) => (n * 31 + c) % palette.Length);
        var text = Label(letters.Length == 0 ? "?" : letters, 13, null, FontWeight.SemiBold);
        text.HorizontalAlignment = HorizontalAlignment.Center;
        text.Foreground = Brushes.White;
        return new Border { Child = text, Width = 35, Height = 35, CornerRadius = new CornerRadius(18),
            Background = Brush.Parse(palette[index]), VerticalAlignment = VerticalAlignment.Center };
    }

    private void ShowPerson(Person person, IReadOnlyList<Meeting> all) => Do(() =>
    {
        var name = person.Name;
        var ids = person.MeetingIds.ToHashSet();
        var meetings = all.Where(m => ids.Contains(m.Id)).ToList();
        var rename = IconButton("Rename person", "edit", () => Run(async () =>
        {
            var next = await Prompt("Rename across meetings", "Name", name);
            if (next == null || next == name) return;
            if (busy) return;
            var owner = archive;
            busy = true;
            page.IsEnabled = false;
            try
            {
                if (!await Task.Run(() => Speakers.Rename(owner, speech, name, next)))
                {
                    Notice("A saved voice already has that name. Choose a different name.", true);
                    return;
                }
                if (!quitting && section == Section.People && owner == archive) RefreshPeople();
            }
            finally { busy = false; page.IsEnabled = true; }
        }, "archive"));
        rename.IsVisible = meetings.All(archive.CanEdit);
        var contents = Stack(21, Columns("Auto,*,Auto", Box(Avatar(name), new Thickness(0, 0, 12, 0)), Heading(name, 26), rename),
            Hint(person.MeetingCount == 0 ? "Saved voice" : $"{Count(person.MeetingCount)}  ·  Last met {person.LastSeen.LocalDateTime:D}"));
        if (speech.KnownVoices.Contains(name, StringComparer.OrdinalIgnoreCase))
            contents.Children.Add(Btn("Forget saved voice…", () => Run(async () =>
            {
                if (await Confirm("Forget this voice?", "Speaker names in saved meetings will stay as they are.", "Forget", true))
                {
                    speech.ForgetVoice(name);
                    RefreshPeople();
                }
            })));
        contents.Children.Add(Rule());
        contents.Children.Add(Heading("Meetings", 18));
        foreach (var m in meetings)
        {
            var item = Btn(m.Title, () =>
            {
                personFilter = name;
                filter = sourceFilter = null;
                archived = false;
                chosen = m.Id;
                OpenLibrary();
            }, "flat");
            item.HorizontalAlignment = HorizontalAlignment.Stretch;
            item.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            item.Content = Columns("*,Auto", Label(m.Title, weight: FontWeight.Medium), Hint($"{m.StartedAt.LocalDateTime:d}"));
            contents.Children.Add(item);
        }
        detail.Content = new ScrollViewer { Content = Box(contents, new Thickness(36, 38)) };
    }, "archive");
}
