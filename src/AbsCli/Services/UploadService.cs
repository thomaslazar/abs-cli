using System.Text.Json;
using System.Web;
using AbsCli.Api;
using AbsCli.Models;

namespace AbsCli.Services;

public class UploadService
{
    private static readonly NLog.Logger _logger = NLog.LogManager.GetCurrentClassLogger();
    private readonly AbsApiClient _client;

    public UploadService(AbsApiClient client)
    {
        _client = client;
    }

    public async Task<UploadReceipt> UploadAsync(string libraryId, string folderId, string title,
        string? author, string? series, string? sequence,
        IReadOnlyList<(string LocalPath, string UploadName)> files, bool overwrite = false)
    {
        var uploadTitle = sequence != null ? $"{sequence}. - {title}" : title;
        using var content = BuildUploadContent(libraryId, folderId, uploadTitle, author, series, files, overwrite);
        var hint = overwrite ? "'upload', 'update' and 'delete' permission" : "'upload' permission";
        await _client.PostMultipartAsync(ApiEndpoints.Upload, content, hint,
            timeout: Timeout.InfiniteTimeSpan);

        // ABS's upload endpoint returns HTTP 200 with an empty body (see
        // server/controllers/MiscController.js handleUpload → res.sendStatus(200)).
        // Synthesise a receipt from the request so callers have a concrete
        // success signal instead of empty stdout.
        return new UploadReceipt
        {
            Uploaded = true,
            Title = uploadTitle,
            Author = author,
            Series = series,
            LibraryId = libraryId,
            FolderId = folderId,
            RelPath = FilenameSanitizer.PredictRelPath(author, series, uploadTitle),
            Files = files.Select(f => f.UploadName).ToList(),
        };
    }

    /// <summary>
    /// Build the multipart body for an upload. Separate from <see cref="UploadAsync"/>
    /// so tests can construct a body without an HTTP server — the 2 GB failure this
    /// guards against is client-side, thrown while the body is assembled.
    /// </summary>
    /// <remarks>
    /// File parts are <see cref="StreamContent"/>, not <see cref="ByteArrayContent"/>:
    /// buffering a file into a byte[] caps uploads at .NET's 2 GB array limit, which
    /// ordinary 35h+ single-file m4b volumes exceed. The caller MUST dispose the
    /// returned content — that is what closes the open file handles.
    /// </remarks>
    internal static MultipartFormDataContent BuildUploadContent(string libraryId, string folderId,
        string uploadTitle, string? author, string? series,
        IReadOnlyList<(string LocalPath, string UploadName)> files, bool overwrite = false)
    {
        var content = new MultipartFormDataContent();
        try
        {
            content.Add(new StringContent(libraryId), "library");
            content.Add(new StringContent(folderId), "folder");
            content.Add(new StringContent(uploadTitle), "title");
            if (author != null)
                content.Add(new StringContent(author), "author");
            if (series != null)
                content.Add(new StringContent(series), "series");
            if (overwrite)
                content.Add(new StringContent("true"), "overwrite");
            for (int i = 0; i < files.Count; i++)
            {
                // No explicit Content-Type: ByteArrayContent sent none either, and the
                // wire format must not change.
                var fileContent = new StreamContent(File.OpenRead(files[i].LocalPath));
                content.Add(fileContent, i.ToString(), files[i].UploadName);
            }
            return content;
        }
        catch
        {
            content.Dispose();
            throw;
        }
    }

    public async Task<string> ResolveFolderIdAsync(string libraryId)
    {
        var library = await _client.GetAsync(ApiEndpoints.Library(libraryId),
            AppJsonContext.Default.Library);
        if (library.Folders.Count == 0)
        {
            _logger.Error("Library has no folders configured.");
            Environment.Exit(1);
        }
        if (library.Folders.Count > 1)
        {
            _logger.Error(
                $"Library has {library.Folders.Count} folders. Specify --folder <id>.\n" +
                "Use 'abs-cli libraries get --id <id>' to see folder IDs.");
            Environment.Exit(1);
        }
        return library.Folders[0].Id;
    }

    /// <summary>
    /// Poll items list (sorted by addedAt desc) and return the just-uploaded
    /// item, matched against <paramref name="expectedRelPath"/> with tolerant
    /// per-segment prefix matching (see <see cref="RelPathMatcher"/>) because
    /// the CLI's predicted path and ABS's stored path diverge in the truncated
    /// tail of long segments. Returns null if nothing matches within the window
    /// OR if more than one recent item matches — an unresolvable collision the
    /// caller must not guess at.
    /// </summary>
    public async Task<LibraryItemMinified?> WaitForItemByPathAsync(
        string libraryId, string expectedRelPath,
        int timeoutSeconds = 120, int pollIntervalMs = 3000)
    {
        var deadline = DateTime.UtcNow.AddSeconds(timeoutSeconds);
        while (DateTime.UtcNow < deadline)
        {
            var query = HttpUtility.ParseQueryString("");
            query["sort"] = "addedAt";
            query["desc"] = "1";
            query["limit"] = "20";
            var url = ApiEndpoints.LibraryItems(libraryId) + "?" + query;
            var result = await _client.GetAsync(url, AppJsonContext.Default.PaginatedResponse);
            var candidates = new List<(string RelPath, JsonElement Element)>();
            foreach (var itemElement in result.Results)
            {
                if (!itemElement.TryGetProperty("relPath", out var relPathProp)) continue;
                var relPath = relPathProp.GetString();
                if (relPath == null) continue;
                // ABS stores relPath with a leading slash; strip it for comparison.
                candidates.Add((relPath.TrimStart('/'), itemElement));
            }
            var matches = RelPathMatcher.Matches(expectedRelPath, candidates.Select(c => c.RelPath));
            if (matches.Count == 1)
            {
                var element = candidates.First(c => c.RelPath == matches[0]).Element;
                return JsonSerializer.Deserialize(element.GetRawText(),
                    AppJsonContext.Default.LibraryItemMinified);
            }
            // matches.Count > 1 ⇒ ambiguous collision; polling won't resolve it.
            if (matches.Count > 1) return null;
            await Task.Delay(pollIntervalMs);
        }
        return null;
    }
}
