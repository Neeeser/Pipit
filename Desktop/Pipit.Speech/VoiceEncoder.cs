using System.Runtime.InteropServices;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.SafeDirectories)]

namespace Pipit.Speech;

// sherpa-onnx 2.0.4 expects UTF-8 paths on every platform. Its managed
// wrapper uses LPStr on Windows and does not check for a null extractor.
// A path outside the system code page can otherwise crash the first read.
internal sealed partial class VoiceEncoder : IDisposable
{
    private const string Library = "sherpa-onnx-c-api";
    private nint handle;
    private readonly int dimensions;

    public VoiceEncoder(string path, int dimensions)
    {
        if (!File.Exists(path)) throw InvalidModel();
        this.dimensions = dimensions;
        var config = new Config { Model = Marshal.StringToCoTaskMemUTF8(path), Threads = 2 };
        try { handle = Create(in config); }
        finally { Marshal.FreeCoTaskMem(config.Model); }
        if (handle == 0) throw InvalidModel();
        if (Dimension(handle) != dimensions)
        {
            Dispose();
            throw InvalidModel();
        }
    }

    public void Dispose()
    {
        if (handle != 0) Destroy(handle);
        handle = 0;
    }

    private static InvalidDataException InvalidModel() =>
        new("Pipit couldn’t load the voice model. Verify the speech models in Settings or turn off voice recognition.");

    public Input CreateStream()
    {
        ObjectDisposedException.ThrowIf(handle == 0, this);
        nint stream = CreateInput(handle);
        if (stream == 0) throw InvalidModel();
        return new Input(this, stream);
    }

    internal sealed class Input(VoiceEncoder owner, nint stream) : IDisposable
    {
        private nint input = stream;

        public void Accept(ReadOnlySpan<float> samples)
        {
            ObjectDisposedException.ThrowIf(owner.handle == 0 || input == 0, this);
            AcceptSamples(input, WaveTrack.Rate, samples, samples.Length);
        }

        public float[]? Finish()
        {
            ObjectDisposedException.ThrowIf(owner.handle == 0 || input == 0, this);
            Complete(input);
            if (IsReady(owner.handle, input) == 0) return null;
            nint vector = Compute(owner.handle, input);
            if (vector == 0) return null;
            try
            {
                var result = new float[owner.dimensions];
                Marshal.Copy(vector, result, 0, result.Length);
                return result;
            }
            finally { FreeVector(vector); }
        }

        public void Dispose()
        {
            if (input != 0) DestroyInput(input);
            input = 0;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Config
    {
        public nint Model;
        public int Threads, Debug;
        public nint Provider; // NULL selects CPU in this API.
    }

    [LibraryImport(Library, EntryPoint = "SherpaOnnxCreateSpeakerEmbeddingExtractor")]
    private static partial nint Create(in Config config);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxDestroySpeakerEmbeddingExtractor")]
    private static partial void Destroy(nint handle);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxSpeakerEmbeddingExtractorDim")]
    private static partial int Dimension(nint handle);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxSpeakerEmbeddingExtractorCreateStream")]
    private static partial nint CreateInput(nint handle);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxDestroyOnlineStream")]
    private static partial void DestroyInput(nint stream);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxOnlineStreamAcceptWaveform")]
    private static partial void AcceptSamples(nint stream, int rate, ReadOnlySpan<float> samples, int count);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxOnlineStreamInputFinished")]
    private static partial void Complete(nint stream);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxSpeakerEmbeddingExtractorIsReady")]
    private static partial int IsReady(nint handle, nint stream);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding")]
    private static partial nint Compute(nint handle, nint stream);
    [LibraryImport(Library, EntryPoint = "SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding")]
    private static partial void FreeVector(nint vector);
}
