using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Pipit.Speech;

namespace Pipit.CloudSpeech;

public enum OpenAISpeechModel { Diarize, Whisper, Transcribe }

public sealed class OpenAISpeechException : Exception
{
    internal OpenAISpeechException(string message) : base(message) { }
}

/// <summary>
/// Call only after the user chose to send this recording to OpenAI.
/// The caller owns consent, key storage and any decision to retry.
/// </summary>
public sealed class OpenAITranscriber
{
    public static Uri Endpoint { get; } = new("https://api.openai.com/v1/audio/transcriptions");
    internal static HttpClientHandler CreateHandler() => new() { AllowAutoRedirect = false, UseCookies = false };
    private static readonly HttpClient Shared = new(CreateHandler()) { Timeout = TimeSpan.FromMinutes(8) };
    private readonly HttpClient client;
    private readonly AuthenticationHeaderValue authorization;
    private readonly OpenAISpeechModel model;
    private readonly string identifier;

    public OpenAITranscriber(string apiKey, OpenAISpeechModel model = OpenAISpeechModel.Diarize)
        : this(apiKey, model, Shared) { }

    internal OpenAITranscriber(string apiKey, OpenAISpeechModel model, HttpClient client)
    {
        this.client = client;
        this.model = model;
        identifier = model switch
        {
            OpenAISpeechModel.Diarize => "gpt-4o-transcribe-diarize",
            OpenAISpeechModel.Whisper => "whisper-1",
            OpenAISpeechModel.Transcribe => "gpt-transcribe",
            _ => throw new OpenAISpeechException("Choose an OpenAI transcription model in Settings.")
        };
        if (string.IsNullOrWhiteSpace(apiKey) || apiKey.Any(c => c < '!' || c > '~'))
            throw new OpenAISpeechException("Enter a valid OpenAI API key in Settings.");
        authorization = new AuthenticationHeaderValue("Bearer", apiKey);
    }

    public Task<SpeechResult> TranscribeAsync(SpeechRequest request, IProgress<SpeechProgress>? progress = null,
        CancellationToken cancellationToken = default) =>
        Task.Run(() => TranscribeTracks(request, progress, cancellationToken), cancellationToken);

    private async Task<SpeechResult> TranscribeTracks(SpeechRequest request, IProgress<SpeechProgress>? progress,
        CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        string? language = request.Language?.Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(language) || language == "auto") language = null;
        if (language != null && (language.Length != 2 || language.Any(c => !char.IsAsciiLetter(c))))
            throw new OpenAISpeechException("Choose a spoken language in Settings or use automatic detection.");
        if (!ValidOffset(request.MicrophoneOffsetSeconds) || !ValidOffset(request.SystemOffsetSeconds))
            throw new OpenAISpeechException("The recording has invalid track times. Import the original recording again.");

        // Open both sources before the first upload. In particular, a missing
        // call track must not leave a partially submitted microphone track.
        using var microphone = AudioUpload.Open(request.MicrophonePath);
        using var system = string.IsNullOrWhiteSpace(request.SystemPath) ? null : AudioUpload.Open(request.SystemPath);
        long total = microphone.Frames + (system?.Frames ?? 0);
        if (total == 0) throw new OpenAISpeechException("The recording contains no audio.");
        string? owner = system != null || !request.SeparateMicrophoneSpeakers
            ? string.IsNullOrWhiteSpace(request.LocalSpeaker) ? "You" : request.LocalSpeaker.Trim()
            : null;
        var turns = new List<SpeechTurn>();
        double duration = 0;
        long done = 0;
        progress?.Report(new("Preparing audio for OpenAI", 0));
        await Track(microphone, SpeechTrack.Microphone, request.MicrophoneOffsetSeconds, owner).ConfigureAwait(false);
        if (system != null)
            await Track(system, SpeechTrack.System, request.SystemOffsetSeconds, null).ConfigureAwait(false);
        token.ThrowIfCancellationRequested();
        progress?.Report(new("Transcription complete", 1));
        return new SpeechResult(turns.OrderBy(t => t.StartSeconds).ToArray(), duration, identifier);

        async Task Track(WaveTrack wave, SpeechTrack track, double offset, string? local)
        {
            if (wave.Frames == 0) return;
            duration = Math.Max(duration, offset + WaveTrack.Seconds(wave.Frames));
            var speakers = new SpeakerLabels(track, local);
            string message = track == SpeechTrack.Microphone
                ? "Transcribing microphone audio with OpenAI" : "Transcribing call audio with OpenAI";
            for (long first = 0; first < wave.Frames;)
            {
                token.ThrowIfCancellationRequested();
                progress?.Report(new(message, done / (double)total));
                var chunk = AudioUpload.Read(wave, first, model, token);
                if (chunk.Audio != null)
                {
                    var response = await Send(chunk.Audio, language, token).ConfigureAwait(false);
                    token.ThrowIfCancellationRequested();
                    turns.AddRange(response.Turns(model, speakers, offset + WaveTrack.Seconds(first),
                        WaveTrack.Seconds(chunk.Frames)));
                }
                done += chunk.Frames;
                first += chunk.Frames;
            }
        }
    }

    private static bool ValidOffset(double value) => double.IsFinite(value) && value >= 0;

    private async Task<TranscriptionResponse> Send(byte[] audio, string? language, CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, Endpoint);
        request.Headers.Authorization = authorization;
        var form = new MultipartFormDataContent();
        request.Content = form;
        void Field(string name, string value) => form.Add(new StringContent(value), name);
        Field("model", identifier);
        if (language != null) Field(model == OpenAISpeechModel.Transcribe ? "languages[]" : "language", language);
        switch (model)
        {
            case OpenAISpeechModel.Diarize:
                Field("response_format", "diarized_json");
                Field("chunking_strategy", "auto");
                break;
            case OpenAISpeechModel.Whisper:
                Field("response_format", "verbose_json");
                Field("timestamp_granularities[]", "segment");
                Field("timestamp_granularities[]", "word");
                break;
            case OpenAISpeechModel.Transcribe:
                Field("response_format", "json");
                break;
        }
        var file = new ByteArrayContent(audio);
        file.Headers.ContentType = new MediaTypeHeaderValue("audio/wav");
        form.Add(file, "file", "audio.wav");
        if (form.Headers.ContentLength is null or > 25_000_000)
            throw TooLarge();

        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromMinutes(8));
            // Each upload can be billable. Never replay it automatically or
            // include provider error bodies, headers or audio in exceptions.
            using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead,
                timeout.Token).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode) throw Status(response.StatusCode);
            await response.Content.LoadIntoBufferAsync(4 * 1024 * 1024, timeout.Token).ConfigureAwait(false);
            byte[] data = await response.Content.ReadAsByteArrayAsync(timeout.Token).ConfigureAwait(false);
            return TranscriptionResponse.Parse(data);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            throw new OperationCanceledException(token);
        }
        catch (OperationCanceledException)
        {
            throw new OpenAISpeechException("OpenAI didn’t respond in time. Your recording is safe. Try again later.");
        }
        catch (JsonException) { throw TranscriptionResponse.Invalid(); }
        catch (Exception ex) when (ex is HttpRequestException or IOException)
        {
            throw new OpenAISpeechException("Pipit couldn’t finish the upload to OpenAI. Check your connection and try again.");
        }
    }

    private static OpenAISpeechException TooLarge() =>
        new("OpenAI couldn’t accept this audio size. Try offline transcription.");

    private static OpenAISpeechException Status(HttpStatusCode code) => code switch
    {
        HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden =>
            new("OpenAI rejected the key or model access. Check your API key and permissions in Settings."),
        HttpStatusCode.TooManyRequests =>
            new("OpenAI reached a usage limit. Check your account limits or try again later."),
        HttpStatusCode.RequestEntityTooLarge => TooLarge(),
        HttpStatusCode.BadRequest or HttpStatusCode.NotFound or HttpStatusCode.Gone =>
            new("OpenAI couldn’t use this model or language. Change the transcription settings and try again."),
        >= HttpStatusCode.MultipleChoices and < HttpStatusCode.BadRequest =>
            new("Pipit stopped an OpenAI redirect. Check your connection or transcribe offline."),
        _ => new("OpenAI couldn’t transcribe this recording. Try again later or use offline transcription.")
    };
}
