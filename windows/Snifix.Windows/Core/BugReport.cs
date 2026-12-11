using System.Runtime.InteropServices;

namespace Snifix.Core;

/// "Report a bug": a prefilled GitHub issue, like on the Mac. Only what the person typed and the versions
/// go into it — never requests, tokens or device data.
public static class BugReport
{
    public const string NewIssue = "https://github.com/Bryal52/Snifix/issues/new";
    /// GitHub refuses very long addresses; Cyrillic text grows about six times when encoded.
    public const int MaxUrlLength = 7500;

    public static string Environment()
    {
        var version = typeof(BugReport).Assembly.GetName().Version?.ToString(3) ?? "dev";
        return $"- Snifix {version} (Windows)\n- {RuntimeInformation.OSDescription} · {RuntimeInformation.OSArchitecture}";
    }

    /// The new-issue address with title, body and the "bug" label; shortened to fit MaxUrlLength.
    public static string IssueUrl(string description, string steps, string? environment)
    {
        var what = description.Trim();
        var firstLine = what.Split('\n')[0].Trim();
        if (firstLine.Length == 0) firstLine = "Bug report";
        var title = firstLine.Length > 80 ? firstLine[..79] + "…" : firstLine;
        var text = what;

        string Make()
        {
            var body = $"### What happened\n{text}\n";
            if (steps.Trim().Length > 0) body += $"\n### Steps to repeat\n{steps.Trim()}\n";
            if (environment != null) body += $"\n### Environment\n{environment}\n";
            return $"{NewIssue}?title={Uri.EscapeDataString(title)}&labels=bug&body={Uri.EscapeDataString(body)}";
        }

        var url = Make();
        while (url.Length > MaxUrlLength && text.Length > 40)
        {
            text = text[..(text.Length * 3 / 4)] + "…";
            url = Make();
        }
        return url;
    }
}
