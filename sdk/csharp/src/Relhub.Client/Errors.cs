using System;
using System.Net;

namespace Relhub;

/// <summary>The error codes of the API; they are the same over REST and JSON-RPC.</summary>
public static class ErrorCodes
{
    public const string InvalidArgument = "invalid_argument";
    public const string NotFound = "not_found";
    public const string Unauthorized = "unauthorized";
    public const string Forbidden = "forbidden";
    public const string Conflict = "conflict";
    public const string TooLarge = "too_large";
    public const string Unavailable = "unavailable";
    public const string Internal = "internal";

    /// <summary>The code for an HTTP status that came without an error body (a proxy, a wrong base URL).</summary>
    public static string FromStatus(HttpStatusCode status) => (int)status switch
    {
        400 => InvalidArgument,
        404 => NotFound,
        401 => Unauthorized,
        403 => Forbidden,
        409 => Conflict,
        413 => TooLarge,
        502 or 503 or 504 => Unavailable,
        _ => Internal,
    };
}

/// <summary>
/// An error answered by the server, or a manifest that fails verification. <see cref="Code"/> is one of
/// <see cref="ErrorCodes"/>; <see cref="Exception.Message"/> reads "code: message".
/// </summary>
public class RelhubException : Exception
{
    public RelhubException(string code, string message, int? httpStatus = null)
        : base(code + ": " + message)
    {
        Code = code;
        ServerMessage = message;
        HttpStatus = httpStatus;
    }

    /// <summary>One of <see cref="ErrorCodes"/>.</summary>
    public string Code { get; }

    /// <summary>The message without the code prefix.</summary>
    public string ServerMessage { get; }

    /// <summary>The HTTP status of the answer, when there was one.</summary>
    public int? HttpStatus { get; }
}

/// <summary>A downloaded package does not match its signed manifest (size or SHA-256). The partial file was discarded.</summary>
public sealed class ChecksumException : Exception
{
    public ChecksumException(string message) : base(message)
    {
    }
}

/// <summary>An answer that is not worth retrying blindly but also not an API error: 5xx and 429 during a download.</summary>
internal sealed class HttpStatusException : Exception
{
    public HttpStatusException(HttpStatusCode status) : base("relhub: the server answered HTTP " + (int)status)
    {
        Status = status;
    }

    public HttpStatusCode Status { get; }
}

/// <summary>The partial download was thrown away; the next request starts at zero.</summary>
internal sealed class RestartDownloadException : Exception
{
    public RestartDownloadException() : base("restart download")
    {
    }
}
