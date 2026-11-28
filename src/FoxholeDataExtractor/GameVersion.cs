using System.Text;
using System.Text.RegularExpressions;

namespace FoxholeDataExtractor;

/// <summary>
/// Foxhole's in-game version (e.g. "1.67.10.2" = Update 67, hotfix 10.2).
/// The Steam build id only changes per upload, so this is the only reliable way to tell
/// which public "Update XX" a given installation belongs to.
/// </summary>
public sealed record GameVersion(string Version, int Update)
{
    public string UpdateDirectory => $"update-{Update}";

    private static readonly Regex Candidate = new(@"(?<=\x00)\d+\.\d+\.\d+\.\d+(?=\x00)", RegexOptions.Compiled);

    /// <summary>
    /// The version string is stored as UTF-16 inside War-Win64-Shipping.exe. The PE resource
    /// (ProductVersion/FileVersion) is not kept up to date by the developers, so it is ignored.
    /// </summary>
    public static GameVersion? Detect(string gameDirectory)
    {
        var exe = Path.Combine(gameDirectory, "War", "Binaries", "Win64", "War-Win64-Shipping.exe");
        if (!File.Exists(exe)) return null;

        var bytes = File.ReadAllBytes(exe);
        System.Version? best = null;
        foreach (var offset in new[] { 0, 1 })
        {
            var text = Encoding.Unicode.GetString(bytes, offset, bytes.Length - offset);
            foreach (Match m in Candidate.Matches(text))
            {
                var before = text.Substring(Math.Max(0, m.Index - 40), Math.Min(40, m.Index));
                if (before.Contains("Version", StringComparison.Ordinal)) continue;
                if (System.Version.TryParse(m.Value, out var v) && (best == null || v > best)) best = v;
            }
        }
        return best == null ? null : new GameVersion(best.ToString(), best.Minor);
    }
}
