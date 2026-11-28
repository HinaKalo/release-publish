using System.Collections.Generic;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub;

// Calls that change things. Each needs a token: an admin token, or one scoped to the app where noted.
public sealed partial class RelhubClient
{
    private static string AppPath(string app, string? platform = null, params string[] rest)
    {
        var path = "v1/apps/" + Segment(app);
        if (!string.IsNullOrEmpty(platform))
        {
            path += "/" + Segment(platform);
        }
        foreach (var part in rest)
        {
            path += "/" + part;
        }
        return path;
    }

    /// <summary>Registers an app (admin token).</summary>
    public Task<App> CreateAppAsync(CreateAppParams parameters, CancellationToken ct = default)
        => SendJsonAsync<App>(HttpMethod.Post, "v1/apps", null, parameters, ct);

    /// <summary>Changes an app's name or description (admin token).</summary>
    public Task<App> UpdateAppAsync(UpdateAppParams parameters, CancellationToken ct = default)
        => SendJsonAsync<App>(HttpMethod.Patch, AppPath(parameters.App), null, parameters, ct);

    /// <summary>Points a channel at an existing release; a lower one is a rollback (app or admin token).</summary>
    public Task<Manifest> PromoteAsync(PromoteParams parameters, CancellationToken ct = default)
        => SendJsonAsync<Manifest>(HttpMethod.Post, AppPath(parameters.App, parameters.Platform, "channels", Segment(parameters.Channel)), null, parameters, ct);

    /// <summary>Changes a channel's minimum version; 0 removes it (app or admin token).</summary>
    public Task<Manifest> SetMinAsync(SetMinParams parameters, CancellationToken ct = default)
        => SendJsonAsync<Manifest>(HttpMethod.Patch, AppPath(parameters.App, parameters.Platform, "channels", Segment(parameters.Channel)), null, parameters, ct);

    /// <summary>Withdraws a release; one a channel still offers is a conflict (app or admin token).</summary>
    public Task<Release> YankAsync(YankParams parameters, CancellationToken ct = default)
        => SendJsonAsync<Release>(HttpMethod.Post, AppPath(parameters.App, parameters.Platform, "releases", Inv(parameters.VersionCode), "yank"), null, parameters, ct);

    /// <summary>Restores a withdrawn release (app or admin token).</summary>
    public Task<Release> UnyankAsync(YankParams parameters, CancellationToken ct = default)
        => SendJsonAsync<Release>(HttpMethod.Post, AppPath(parameters.App, parameters.Platform, "releases", Inv(parameters.VersionCode), "unyank"), null, null, ct);

    /// <summary>The counters of an app, or of all apps when <paramref name="app"/> is empty (admin token).</summary>
    public Task<StatsResult> GetStatsAsync(string? app = null, CancellationToken ct = default)
    {
        var query = string.IsNullOrEmpty(app) ? null : new[] { new KeyValuePair<string, string>("app", app) };
        return GetJsonAsync<StatsResult>("v1/stats", query, ct);
    }

    /// <summary>Issues an API token (admin token). The secret is in the result, once.</summary>
    public Task<CreateTokenResult> CreateTokenAsync(CreateTokenParams parameters, CancellationToken ct = default)
        => SendJsonAsync<CreateTokenResult>(HttpMethod.Post, "v1/tokens", null, parameters, ct);

    /// <summary>Lists the issued tokens (admin token).</summary>
    public async Task<IReadOnlyList<TokenInfo>> ListTokensAsync(CancellationToken ct = default)
        => (await GetJsonAsync<TokenList>("v1/tokens", null, ct).ConfigureAwait(false)).Tokens;

    /// <summary>Deletes a token (admin token).</summary>
    public Task RevokeTokenAsync(string id, CancellationToken ct = default)
        => SendAsync(HttpMethod.Delete, "v1/tokens/" + Segment(id), null, ct);
}
