using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Pipit.Speech;

// These are the same assets used by EchoModels.swift. Pin the files before
// interpreting either layout so a damaged installation cannot change offsets.
internal static class EchoWeights
{
    private static readonly string Folder = Path.Combine(AppContext.BaseDirectory, "EchoModels");
    private const string Filter = "localvqe-v1.4-aec-2.7K-f32.gguf";
    private const string Network = "dtln-aec-512";
    private const string FilterHash = "d79f824f6ee6f58b2a7108d1df90db51c42c15a7400a5addbd3be9972ba657a4";
    private const string NetworkHash = "df98981891afaeccd41e3afecf96588abc2fbfc5e944d1f42ba1886483d22431";
    private const string IndexHash = "048b10f9c53ece549c5eca53b8f173d602d8b0f3eaacd570aa3b6ba5376123a8";

    private static InvalidDataException Invalid() =>
        new("Pipit couldn’t load its echo filter. Reinstall Pipit to restore it. Your recording is safe.");

    private static void Verify(ReadOnlySpan<byte> content, string sha256)
    {
        if (!BitConverter.IsLittleEndian || Convert.ToHexStringLower(SHA256.HashData(content)) != sha256)
            throw Invalid();
    }

    public static Dictionary<string, float[]> LoadNetwork()
    {
        string index = File.ReadAllText(Path.Combine(Folder, Network + ".json")).ReplaceLineEndings("\n");
        Verify(Encoding.UTF8.GetBytes(index), IndexHash);
        using var manifest = JsonDocument.Parse(index);
        using var input = File.OpenRead(Path.Combine(Folder, Network + ".weights"));
        if (input.Length != manifest.RootElement.GetProperty("bytes").GetInt32()) throw Invalid();
        var weights = new Dictionary<string, float[]>();
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        foreach (var tensor in manifest.RootElement.GetProperty("tensors").EnumerateArray())
        {
            if (input.Position != tensor.GetProperty("offset").GetInt32()) throw Invalid();
            var values = new float[tensor.GetProperty("count").GetInt32()];
            var bytes = MemoryMarshal.AsBytes(values.AsSpan());
            input.ReadExactly(bytes);
            hash.AppendData(bytes);
            weights.Add(tensor.GetProperty("name").GetString()!, values);
        }
        if (input.Position != input.Length || Convert.ToHexStringLower(hash.GetHashAndReset()) != NetworkHash)
            throw Invalid();
        return weights;
    }

    public static Dictionary<string, float[]> LoadFilter()
    {
        byte[] bytes = File.ReadAllBytes(Path.Combine(Folder, Filter));
        Verify(bytes, FilterHash);
        using var reader = new BinaryReader(new MemoryStream(bytes));
        string Name() => Encoding.UTF8.GetString(reader.ReadBytes(checked((int)reader.ReadUInt64())));
        // This GGUF v3 file uses strings, 32-bit scalars and booleans for
        // metadata and stores every tensor as 32-bit floats.
        if (reader.ReadUInt32() != 0x46554747 || reader.ReadUInt32() != 3) throw Invalid();
        long tensors = reader.ReadInt64(), metadata = reader.ReadInt64();
        for (int i = 0; i < metadata; i++)
        {
            Name();
            switch (reader.ReadUInt32())
            {
                case 4 or 5 or 6: reader.ReadUInt32(); break;
                case 7: reader.ReadBoolean(); break;
                case 8: Name(); break;
                default: throw Invalid();
            }
        }
        var entries = new List<(string Name, int Offset, int Count)>();
        for (int i = 0; i < tensors; i++)
        {
            string name = Name();
            int dimensions = reader.ReadInt32(), count = 1;
            for (int j = 0; j < dimensions; j++) count = checked(count * (int)reader.ReadUInt64());
            if (reader.ReadUInt32() != 0) throw Invalid();
            entries.Add((name, checked((int)reader.ReadUInt64()), count));
        }
        int start = ((int)reader.BaseStream.Position + 31) & ~31;
        return entries.ToDictionary(e => e.Name, e =>
            MemoryMarshal.Cast<byte, float>(bytes.AsSpan(start + e.Offset, e.Count * sizeof(float))).ToArray());
    }
}
