using System.Runtime.InteropServices;

namespace Pipit.Speech;

// transcribe.cpp 0.6.0 exposes a C interface. The vendor's Swift bindings
// only ship for Apple devices. The library checks the size of each struct.
internal static partial class Native
{
    private const string Library = "pipit-transcribe";
    private static readonly object Gate = new();
    private static nint libraryHandle;
    private static bool ready;

    static Native()
    {
        NativeLibrary.SetDllImportResolver(typeof(Native).Assembly,
            (name, _, _) => name == Library && libraryHandle != 0 ? libraryHandle : 0);
    }

    public static void Initialize(SpeechAssets assets)
    {
        lock (Gate)
        {
            if (ready) return;
            if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("GGML_BACKEND_PATH")))
                throw new InvalidOperationException("Remove GGML_BACKEND_PATH before starting Pipit to use the verified speech engine.");

            string directory = assets.ExtractRuntime();
            string name = OperatingSystem.IsWindows() ? "transcribe.dll" :
                OperatingSystem.IsMacOS() ? "libtranscribe.dylib" : "libtranscribe.so";
            string file = Path.Combine(directory, name);
            libraryHandle = LoadLibrary(file, OperatingSystem.IsWindows());

            if (Marshal.PtrToStringUTF8(Version()) != SpeechAssets.EngineVersion)
                throw new InvalidDataException("The speech engine version is incompatible. Download the speech models again.");
            CheckSize<LoadOptions>(0);
            CheckSize<SessionOptions>(1);
            CheckSize<RunOptions>(2);
            CheckSize<Word>(7);
            CheckSize<Extension>(12);
            CheckSize<SpeakerSegment>(14);
            CheckSize<BackendOptions>(15);
            CheckSize<SeparationOptions>(18);
            CheckSize<RoleOptions>(17);
            CheckSize<RoleOptions>(25);
            CheckSize<VadOptions>(26);
            CheckSize<VadResult>(27);
            CheckSize<VadSegment>(28);
            SetLog(0, 0);
            // Choosing CPU at model load is too late. Backend discovery can
            // run graphics driver code, including on machines with broken drivers.
            var backends = new BackendOptions
            {
                Size = (ulong)Marshal.SizeOf<BackendOptions>(),
                Directory = Marshal.StringToCoTaskMemUTF8(directory),
                Allowed = 1
            };
            try { Check(InitBackends(in backends), default); }
            finally { Marshal.FreeCoTaskMem(backends.Directory); }
            ready = true;
        }
    }

    internal static nint LoadLibrary(string file, bool windows)
    {
        try
        {
            // Windows must resolve ggml beside transcribe.dll, never from the current folder.
            return NativeLibrary.Load(file, typeof(Native).Assembly,
                DllImportSearchPath.UseDllDirectoryForDependencies | DllImportSearchPath.System32 |
                DllImportSearchPath.ApplicationDirectory);
        }
        catch (DllNotFoundException error) when (windows)
        {
            throw new DllNotFoundException("Windows couldn’t start the speech engine. Install the Microsoft Visual C++ x64 Redistributable and restart Pipit.", error);
        }
    }

    private static void CheckSize<T>(int kind) where T : unmanaged
    {
        if (StructSize(kind) != (nuint)Marshal.SizeOf<T>())
            throw new InvalidDataException($"Pipit cannot load this speech engine. Its interface has changed ({kind}).");
    }

    public static void Check(int result, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (result == 0) return;
        throw new InvalidOperationException(result switch
        {
            7 => "There is not enough memory to process this meeting. Close other apps and try again.",
            10 => "The local speech model does not support this language. Choose another language or use automatic detection.",
            18 or 19 => "The speech model stopped before the end of a phrase. Try transcribing again.",
            _ => $"The offline speech engine stopped (code {result}). Try processing the recording again."
        });
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BackendOptions
    {
        public ulong Size;
        public nint Directory;
        public uint Allowed;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct LoadOptions
    {
        public ulong Size;
        public int Backend;
        public nint Device;
        public byte NoMemoryMap, MetadataOnly;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct SessionOptions
    {
        public ulong Size;
        public int Threads, CacheType, Context;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RunOptions
    {
        public ulong Size;
        public int Task, Timestamps, Punctuation, Normalization, Diarize;
        public nint Language, TargetLanguage;
        public byte KeepTags;
        public nint Family;
        public int Drafts;
        public nint Vocabulary;
        public int VocabularyCount;
        public nint Prompt, Prefix;
        public int Style;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Word
    {
        public ulong Size;
        public long StartMs, EndMs;
        public int SegmentIndex, FirstToken, Tokens;
        public nint Text;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct SpeakerSegment
    {
        public ulong Size;
        public long StartMs, EndMs;
        public int Speaker;
        public float Confidence;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RoleOptions
    {
        public ulong Size;
        public int Threads;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Extension
    {
        public ulong Size;
        public uint Kind;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NemotronOptions
    {
        public Extension Header;
        public int Preset;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SeparationOptions
    {
        public ulong Size;
        public nint Family;
    }

    public static unsafe int StartSeparation(nint session, bool live)
    {
        if (!live) return BeginSpeakers(session, 0);
        // A 1.04 s lookahead instead of the offline model's 30.4 s.
        var settings = new NemotronOptions
        {
            Header = new() { Size = (ulong)sizeof(NemotronOptions), Kind = 0x4444334E },
            Preset = 2
        };
        var options = new SeparationOptions { Size = (ulong)sizeof(SeparationOptions), Family = (nint)(&settings) };
        return BeginSpeakers(session, (nint)(&options));
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct VadOptions
    {
        public ulong Size;
        public double Threshold, NegativeThreshold;
        public int MinimumSpeechMs, MinimumSilenceMs, PaddingMs, MaximumSpeechMs;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct VadResult
    {
        public ulong Size;
        public int Probabilities;
        public long FirstFrame;
        public int Segments;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct VadSegment
    {
        public ulong Size;
        public long StartSample, EndSample;
    }

    [LibraryImport(Library, EntryPoint = "transcribe_version")]
    private static partial nint Version();
    [LibraryImport(Library, EntryPoint = "transcribe_abi_struct_size")]
    private static partial nuint StructSize(int kind);
    [LibraryImport(Library, EntryPoint = "transcribe_log_set")]
    private static partial void SetLog(nint callback, nint context);
    [LibraryImport(Library, EntryPoint = "transcribe_allowed_backends")]
    internal static partial uint AllowedBackends();
    [LibraryImport(Library, EntryPoint = "transcribe_init_backends_ex")]
    private static partial int InitBackends(in BackendOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_model_load_params_init")]
    internal static partial void InitLoad(out LoadOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_model_load_file", StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int Load(string path, in LoadOptions options, out nint model);
    [LibraryImport(Library, EntryPoint = "transcribe_model_free")]
    internal static partial void FreeModel(nint model);

    [LibraryImport(Library, EntryPoint = "transcribe_session_params_init")]
    internal static partial void InitSession(out SessionOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_session_init")]
    internal static partial int Open(nint model, in SessionOptions options, out nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_session_free")]
    internal static partial void Close(nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_set_abort_callback")]
    internal static partial void CancelSpeech(nint session, nint callback, nint context);
    [LibraryImport(Library, EntryPoint = "transcribe_run_params_init")]
    internal static partial void InitRun(out RunOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_run")]
    internal static partial int Run(nint session, ReadOnlySpan<float> audio, int samples, in RunOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_n_words")]
    internal static partial int WordCount(nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_get_word")]
    internal static partial int GetWord(nint session, int index, ref Word word);
    [LibraryImport(Library, EntryPoint = "transcribe_full_text")]
    internal static partial nint Text(nint session);

    [LibraryImport(Library, EntryPoint = "transcribe_diarize_session_init")]
    internal static partial int OpenSpeakers(nint model, in RoleOptions options, out nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_session_free")]
    internal static partial void CloseSpeakers(nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_set_abort_callback")]
    internal static partial void CancelSpeakers(nint session, nint callback, nint context);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_stream_begin")]
    internal static partial int BeginSpeakers(nint session, nint options);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_stream_feed")]
    internal static partial int FeedSpeakers(nint session, ReadOnlySpan<float> audio, int samples);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_stream_flush")]
    internal static partial int FlushSpeakers(nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_n_segments")]
    internal static partial int SpeakerSegments(nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_diarize_get_segment")]
    internal static partial int GetSpeaker(nint session, int index, ref SpeakerSegment segment);

    [LibraryImport(Library, EntryPoint = "transcribe_vad_session_init")]
    internal static partial int OpenDetection(nint model, in RoleOptions options, out nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_vad_session_free")]
    internal static partial void CloseDetection(nint session);
    [LibraryImport(Library, EntryPoint = "transcribe_vad_set_abort_callback")]
    internal static partial void CancelDetection(nint session, nint callback, nint context);
    [LibraryImport(Library, EntryPoint = "transcribe_vad_params_init")]
    internal static partial void InitDetection(out VadOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_vad_run")]
    internal static partial int Detect(nint session, ReadOnlySpan<float> audio, int samples, in VadOptions options);
    [LibraryImport(Library, EntryPoint = "transcribe_vad_get_result")]
    internal static partial int DetectionResult(nint session, ref VadResult result);
    [LibraryImport(Library, EntryPoint = "transcribe_vad_get_segment")]
    internal static partial int GetDetection(nint session, int index, ref VadSegment segment);
}
