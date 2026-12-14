using System.CommandLine;
using System.Text.Json;
using AbsCli.Models;
using AbsCli.Output;
using AbsCli.Services;

namespace AbsCli.Commands;

public static class UploadCommand
{
    private static readonly NLog.Logger _logger = NLog.LogManager.GetCurrentClassLogger();
    public static Command Create()
    {
        var libraryOption = new Option<string?>("--library") { Description = "Library ID" };
        var folderOption = new Option<string?>("--folder") { Description = "Folder ID (auto-resolved if library has one folder)" };
        var titleOption = new Option<string>("--title") { Description = "Book title", Required = true };
        var authorOption = new Option<string?>("--author") { Description = "Book author" };
        var seriesOption = new Option<string?>("--series") { Description = "Series name" };
        var sequenceOption = new Option<string?>("--sequence") { Description = "Series sequence (requires --series). Any non-empty string — integer (\"1\"), decimal (\"1.5\"), or free-form (\"0\", \"II\"). Becomes the \"N. -\" prefix on the item folder." };
        var waitOption = new Option<bool>("--wait")
        {
            Description = "After upload, poll until the item appears in the library (up to ~2min) and return its full LibraryItemMinified. Without --wait, a terse UploadReceipt is returned immediately."
        };
        var filesOption = new Option<string[]>("--files") { Description = "File paths to upload (mutually exclusive with --files-manifest)", AllowMultipleArgumentsPerToken = true };
        var prefixSourceDirOption = new Option<bool>("--prefix-source-dir")
        {
            Description = "Prefix each upload filename with its parent directory name (avoids collisions when files from multiple source dirs share basenames)"
        };
        var manifestOption = new Option<string?>("--files-manifest")
        {
            Description = "Path to JSON manifest mapping {src, as} pairs (or '-' for stdin). Mutually exclusive with --files and --prefix-source-dir."
        };
        var overwriteOption = new Option<bool>("--overwrite")
        {
            Description = "Replace existing same-named files in the target folder (needs 'update' and 'delete' too)"
        };
        var command = new Command("upload", "Upload audiobook files to a library")
        {
            libraryOption, folderOption, titleOption, authorOption,
            seriesOption, sequenceOption, waitOption, filesOption,
            prefixSourceDirOption, manifestOption, overwriteOption
        };
        command.AddPermissionRequired("upload");
        command.AddHelpSection("Folder ID",
            "If the library has a single folder, it is auto-resolved.",
            "Otherwise pass --folder <id>.",
            "Run 'abs-cli libraries get --id <id>' to see folder IDs.");
        command.AddHelpSection("Folder structure created",
            "Title                              — when no --author is given",
            "Author/Title                       — when --author is given",
            "Author/Series/Title                — when --author and --series are given",
            "Author/Series/{N}. - {Title}       — when --sequence N is also given (requires --series)");
        command.AddHelpSection("Filename collisions",
            "The CLI rejects duplicate basenames before sending (ABS would 409).",
            "To resolve collisions:",
            "",
            "  --prefix-source-dir    prepend each file's parent directory to the",
            "                         uploaded name (multi-disc / multi-part).",
            "  --files-manifest <p>   JSON mapping source paths to upload names.",
            "                         Schema: [{\"src\":\"path\",\"as\":\"name\"}, ...]",
            "",
            "Target folder already exists: adding files needs 'update'; an existing",
            "file is 409 UPLOAD_PATH_EXISTS unless --overwrite; nesting inside an",
            "existing item is 409 UPLOAD_LIBRARY_ITEM_EXISTS.");
        command.AddExamples(
            "abs-cli upload --title \"The Hobbit\" --author \"J.R.R. Tolkien\" --files hobbit.m4b",
            "abs-cli upload --title \"The Final Empire\" --author \"Brandon Sanderson\" --series \"Mistborn\" --sequence 1 --files part1.mp3 part2.mp3",
            "abs-cli upload --title \"Morning Star\" --author \"Pierce Brown\" --series \"Red Rising\" --sequence 3 --prefix-source-dir --files \"Part 1-2\"/*.mp3 \"Part 3\"/*.mp3",
            "abs-cli upload --title \"My Audiobook\" --files-manifest manifest.json",
            "cat manifest.json | abs-cli upload --title \"My Audiobook\" --files-manifest -");
        command.AddHelpSection("Output",
            "Without --wait: returns an upload receipt. The files have landed but the",
            "item is not scanned yet. The receipt's relPath is a best-effort prediction;",
            "for very long titles ABS truncates path segments, so the real on-disk path",
            "is the server's, not the receipt's.",
            "",
            "With --wait: polls until the item appears and returns it as a",
            "LibraryItemMinified, matched by per-segment path prefix (tolerant of the",
            "server's title truncation). If it can't be auto-confirmed within ~2 min",
            "(still scanning, or a long title colliding with another recent item) the",
            "receipt is emitted with a warning and the command exits 1 — the files are",
            "uploaded regardless, so do not re-upload.");
        command.AddResponseExample<UploadReceipt>();
        command.AddShapeSection("Response shape (with --wait, on success)",
            "LibraryItemMinified — same shape as 'abs-cli items get --help'.");
        command.SetAction(async (parseResult, cancellationToken) =>
        {
            var library = parseResult.GetValue(libraryOption);
            var folder = parseResult.GetValue(folderOption);
            var title = parseResult.GetValue(titleOption)!;
            var author = parseResult.GetValue(authorOption);
            var series = parseResult.GetValue(seriesOption);
            var sequence = parseResult.GetValue(sequenceOption);
            var wait = parseResult.GetValue(waitOption);
            var files = parseResult.GetValue(filesOption) ?? Array.Empty<string>();
            var prefixSourceDir = parseResult.GetValue(prefixSourceDirOption);
            var manifestPath = parseResult.GetValue(manifestOption);
            var overwrite = parseResult.GetValue(overwriteOption);
            var argError = ValidateUploadArgs(series, sequence, manifestPath, files.Length, prefixSourceDir);
            if (argError != null)
            {
                _logger.Error(argError);
                Environment.Exit(1);
                return 1;
            }
            var uploadList = manifestPath != null
                ? await BuildFromManifestAsync(manifestPath)
                : BuildFromFiles(files, prefixSourceDir);
            foreach (var entry in uploadList)
            {
                if (!File.Exists(entry.LocalPath))
                {
                    _logger.Error($"File not found: {entry.LocalPath}");
                    Environment.Exit(1);
                    return 1;
                }
            }
            var dupError = DetectDuplicates(uploadList);
            if (dupError != null)
            {
                _logger.Error(dupError);
                Environment.Exit(1);
            }
            var (client, config) = CommandHelper.BuildClient(libraryOverride: library);
            var libraryId = CommandHelper.RequireLibrary(config);
            var service = new UploadService(client);
            var folderId = folder ?? await service.ResolveFolderIdAsync(libraryId);
            var receipt = await service.UploadAsync(libraryId, folderId, title, author, series, sequence, uploadList, overwrite);
            if (wait)
            {
                var item = await service.WaitForItemByPathAsync(libraryId, receipt.RelPath);
                if (item == null)
                {
                    _logger.Warn(
                        "Upload succeeded, but the library item could not be auto-confirmed " +
                        "within the wait window — ABS may still be scanning, or the title is " +
                        "long enough that more than one recent item matched the predicted path. " +
                        "The files have landed; do NOT re-upload. Identify the item with: " +
                        "abs-cli items list --sort addedAt --desc --limit 5");
                    ConsoleOutput.WriteJson(receipt, AppJsonContext.Default.UploadReceipt);
                    Environment.Exit(1);
                    return 1;
                }
                ConsoleOutput.WriteJson(item, AppJsonContext.Default.LibraryItemMinified);
            }
            else
            {
                ConsoleOutput.WriteJson(receipt, AppJsonContext.Default.UploadReceipt);
            }
            return 0;
        });
        return command;
    }

    private static List<(string LocalPath, string UploadName)> BuildFromFiles(string[] files, bool prefixSourceDir)
    {
        var result = new List<(string LocalPath, string UploadName)>(files.Length);
        foreach (var file in files)
        {
            var basename = Path.GetFileName(file);
            string uploadName;
            if (prefixSourceDir)
            {
                var parentDir = Path.GetFileName(Path.GetDirectoryName(Path.GetFullPath(file)) ?? "");
                uploadName = string.IsNullOrEmpty(parentDir) ? basename : $"{parentDir} - {basename}";
            }
            else
            {
                uploadName = basename;
            }
            result.Add((file, uploadName));
        }
        return result;
    }

    private static async Task<List<(string LocalPath, string UploadName)>> BuildFromManifestAsync(string manifestPath)
    {
        string json;
        if (manifestPath == "-")
        {
            json = await Console.In.ReadToEndAsync();
        }
        else
        {
            if (!File.Exists(manifestPath))
            {
                _logger.Error($"Manifest file not found: {manifestPath}");
                Environment.Exit(1);
            }
            json = await File.ReadAllTextAsync(manifestPath);
        }
        List<UploadManifestEntry>? entries = null;
        try
        {
            entries = JsonSerializer.Deserialize(json, AppJsonContext.Default.ListUploadManifestEntry);
        }
        catch (JsonException ex)
        {
            _logger.Error($"Manifest is not valid JSON: {ex.Message}");
            Environment.Exit(1);
        }
        var entryError = ValidateManifestEntries(entries);
        if (entryError != null)
        {
            _logger.Error(entryError);
            Environment.Exit(1);
        }
        var result = new List<(string LocalPath, string UploadName)>(entries!.Count);
        foreach (var entry in entries)
        {
            result.Add((entry.Src, entry.TargetName));
        }
        return result;
    }

    /// <summary>
    /// Validates the upload argument combination. Returns null when valid,
    /// otherwise the error message. Branch order matches the historical inline
    /// checks so the first-failing message is unchanged.
    /// </summary>
    internal static string? ValidateUploadArgs(string? series, string? sequence, string? manifestPath, int fileCount, bool prefixSourceDir)
    {
        if (sequence != null && series == null)
            return "--sequence requires --series.";
        if (sequence != null && string.IsNullOrWhiteSpace(sequence))
            return "--sequence must be a non-empty string.";
        if (manifestPath != null && fileCount > 0)
            return "--files and --files-manifest are mutually exclusive.";
        if (manifestPath != null && prefixSourceDir)
            return "--prefix-source-dir and --files-manifest are mutually exclusive.";
        if (manifestPath == null && fileCount == 0)
            return "Pass --files <path>... or --files-manifest <path|->.";
        return null;
    }

    internal static string? ValidateManifestEntries(List<UploadManifestEntry>? entries)
    {
        if (entries == null || entries.Count == 0)
            return "Manifest is empty or null. Provide a non-empty array of {src, as} entries.";
        foreach (var entry in entries)
        {
            if (string.IsNullOrWhiteSpace(entry.Src) || string.IsNullOrWhiteSpace(entry.TargetName))
                return "Manifest entry missing 'src' or 'as'. Each entry must have both.";
        }
        return null;
    }

    internal static string? DetectDuplicates(IReadOnlyList<(string LocalPath, string UploadName)> uploadList)
    {
        var groups = uploadList
            .GroupBy(e => e.UploadName, StringComparer.OrdinalIgnoreCase)
            .Where(g => g.Count() > 1)
            .ToList();
        if (groups.Count == 0)
            return null;
        var lines = new List<string> { "Duplicate filenames in upload — ABS would reject them (409):" };
        foreach (var group in groups)
        {
            lines.Add($"  \"{group.Key}\" maps to {group.Count()} source files:");
            foreach (var entry in group)
            {
                lines.Add($"    {entry.LocalPath}");
            }
        }
        lines.Add("");
        lines.Add("Pass --prefix-source-dir to prefix each upload filename with its parent");
        lines.Add("directory name, or --files-manifest <path> for explicit per-file naming.");
        return string.Join("\n", lines);
    }
}
