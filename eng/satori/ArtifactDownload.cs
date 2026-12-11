using Microsoft.Win32.SafeHandles;
using System;
using System.Buffers;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Threading;
using System.Threading.Tasks;

namespace SatoriPublication
{
    public static class ArtifactDownload
    {
        private const int MinBytesPerConnection = 8 * 1024 * 1024;
        private static readonly HttpClient Client = new HttpClient(new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            MaxConnectionsPerServer = 8
        });

        public static async Task SaveAsync(string repository, long id, string token,
            string partialPath, long expectedBytes, int connections)
        {
            try
            {
                using var lookup = new HttpRequestMessage(HttpMethod.Get,
                    $"https://api.github.com/repos/{repository}/actions/artifacts/{id}/zip");
                lookup.Headers.UserAgent.ParseAdd("SatoriPublisher/1.0");
                lookup.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                using var redirect = await Client.SendAsync(lookup, HttpCompletionOption.ResponseHeadersRead);
                Uri location = redirect.Headers.Location;
                if (redirect.StatusCode != HttpStatusCode.Found || location == null ||
                    !location.IsAbsoluteUri || location.Scheme != Uri.UriSchemeHttps)
                    throw new IOException($"Artifact {id}: GitHub did not return an HTTPS download redirect (HTTP {(int)redirect.StatusCode}).");

                int workers = (int)Math.Clamp(expectedBytes / MinBytesPerConnection, 1, Math.Clamp(connections, 1, 8));
                long sectionSize = expectedBytes / workers;
                using var cancel = new CancellationTokenSource();
                using var first = await GetAsync(location, workers > 1, 0, sectionSize - 1, cancel.Token);
                using SafeFileHandle file = File.OpenHandle(partialPath, FileMode.Create, FileAccess.Write,
                    FileShare.Read, FileOptions.Asynchronous | FileOptions.RandomAccess);
                if (first.StatusCode == HttpStatusCode.OK)
                {
                    await CopyAsync(first, file, 0, expectedBytes, cancel.Token);
                    return;
                }

                ValidateRange(first, 0, sectionSize - 1, expectedBytes);
                RandomAccess.SetLength(file, expectedBytes);
                var work = new List<Task>(workers);
                for (int index = 0; index < workers; index++)
                    work.Add(TransferAsync(index));
                await Task.WhenAll(work);

                async Task TransferAsync(int index)
                {
                    long start = index * sectionSize;
                    long end = index == workers - 1 ? expectedBytes - 1 : start + sectionSize - 1;
                    try
                    {
                        using var next = index == 0 ? null : await GetAsync(location, true, start, end, cancel.Token);
                        if (next != null)
                            ValidateRange(next, start, end, expectedBytes);
                        await CopyAsync(next ?? first, file, start, end - start + 1, cancel.Token);
                    }
                    catch
                    {
                        cancel.Cancel();
                        throw;
                    }
                }
            }
            catch (HttpRequestException error)
            {
                // A signed storage URL must never appear in a publication log.
                throw new IOException($"Artifact {id}: HTTP transport failed ({error.HttpRequestError}).");
            }
        }

        private static async Task<HttpResponseMessage> GetAsync(Uri location, bool range, long start, long end,
            CancellationToken cancel)
        {
            for (int attempt = 0; ; attempt++)
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, location);
                if (range)
                    request.Headers.Range = new RangeHeaderValue(start, end);
                var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancel);
                if (attempt == 2 || (int)response.StatusCode is not (408 or 429 or 500 or 502 or 503 or 504))
                    return response;

                var retry = response.Headers.RetryAfter;
                var delay = retry?.Delta ?? (retry?.Date - DateTimeOffset.UtcNow) ?? TimeSpan.FromSeconds(1 << attempt);
                response.Dispose();
                if (delay > TimeSpan.Zero)
                    await Task.Delay(delay, cancel);
            }
        }

        private static void ValidateRange(HttpResponseMessage response, long start, long end, long total)
        {
            var range = response.Content.Headers.ContentRange;
            if (response.StatusCode != HttpStatusCode.PartialContent)
                throw new IOException($"Storage returned HTTP {(int)response.StatusCode} for byte range {start}-{end}.");
            if (range?.Unit != "bytes" || range.From != start || range.To != end || range.Length != total)
                throw new InvalidDataException($"Storage returned an incorrect Content-Range for {start}-{end}.");
        }

        private static async Task CopyAsync(HttpResponseMessage response, SafeFileHandle file, long start,
            long count, CancellationToken cancel)
        {
            long? length = response.Content.Headers.ContentLength;
            if (length.HasValue && length.Value != count)
                throw new InvalidDataException($"Expected {count} bytes at offset {start}, received a Content-Length of {length}.");

            using var stream = await response.Content.ReadAsStreamAsync(cancel);
            byte[] buffer = ArrayPool<byte>.Shared.Rent(128 * 1024);
            try
            {
                long copied = 0;
                while (copied < count)
                {
                    int size = (int)Math.Min(buffer.Length, count - copied);
                    int read = await stream.ReadAsync(buffer.AsMemory(0, size), cancel);
                    if (read == 0)
                        throw new EndOfStreamException($"Transfer ended at offset {start + copied}, expected {start + count}.");
                    await RandomAccess.WriteAsync(file, buffer.AsMemory(0, read), start + copied, cancel);
                    copied += read;
                }
                if (!length.HasValue && await stream.ReadAsync(buffer.AsMemory(0, 1), cancel) != 0)
                    throw new InvalidDataException("Storage returned bytes beyond the requested extent.");
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }
    }
}
