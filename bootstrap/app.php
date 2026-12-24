<?php

use App\Auth\PasskeyRefused;
use App\Http\Locale;
use App\Http\Middleware\Authenticate;
use App\Http\Middleware\RefuseDebugInProduction;
use App\Http\Middleware\RequireStepUp;
use App\Http\Middleware\RequireTokenAbility;
use App\Http\Middleware\SecurityHeaders;
use App\Http\Middleware\SetLocale;
use App\Http\Middleware\ValidateCsrfToken;
use App\Http\Problem;
use App\MailServer\Exceptions\ApiTokensDisabled;
use App\MailServer\Exceptions\ClaimRefused;
use App\MailServer\Exceptions\Conflict;
use App\MailServer\Exceptions\DomainLimitExceeded;
use App\MailServer\Exceptions\ForwardingSensitive;
use App\MailServer\Exceptions\InvitationInvalid;
use App\MailServer\Exceptions\SchemaExtensionMissing;
use App\MailServer\Exceptions\SelfServiceDisabled;
use Illuminate\Auth\AuthenticationException;
use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;
use Illuminate\Foundation\Http\Middleware\PreventRequestForgery;
use Illuminate\Http\Exceptions\HttpResponseException;
use Illuminate\Http\Request;
use Illuminate\Validation\ValidationException;
use Symfony\Component\HttpKernel\Exception\HttpExceptionInterface;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
        api: __DIR__.'/../routes/api.php',
        apiPrefix: 'api/v1',
        commands: __DIR__.'/../routes/console.php',
        health: '/up',
    )
    ->withMiddleware(function (Middleware $middleware): void {
        // Security headers sit outermost so refusals and error pages carry them too.
        $middleware->prepend([SecurityHeaders::class, RefuseDebugInProduction::class]);
        $middleware->web(replace: [PreventRequestForgery::class => ValidateCsrfToken::class]);
        // After the session starts, so the signed-in user's locale is known.
        $middleware->web(append: [SetLocale::class]);
        // There is no login route; guests get a 401 problem from the exception handler.
        $middleware->redirectGuestsTo(fn () => null);
        // A password change (a setup link issued with create-admin --reset) ends every other session
        // of that user: their stored password hash no longer matches, so they get a 401 problem.
        $middleware->authenticateSessions();
        // Routes that need a fresh password or code (POST /auth/confirm-password) answer 423 without one.
        // `auth` also ends a portal session whose mailbox is gone or disabled (App\Http\Middleware\Authenticate).
        // `token-can:<ability>` guards the API token routes (routes/token.php).
        $middleware->alias(['step-up' => RequireStepUp::class, 'auth' => Authenticate::class, 'token-can' => RequireTokenAbility::class]);
    })
    ->withExceptions(function (Exceptions $exceptions): void {
        $exceptions->shouldRenderJsonWhen(
            fn (Request $request) => $request->is('api/*') || $request->expectsJson(),
        );
        $exceptions->dontReport([PasskeyRefused::class, Conflict::class, ClaimRefused::class, DomainLimitExceeded::class, InvitationInvalid::class, SelfServiceDisabled::class, ApiTokensDisabled::class, ForwardingSensitive::class]);

        // Laravel has already turned model-not-found, authorization and token-mismatch
        // exceptions into HttpExceptions by the time this runs.
        $exceptions->render(function (Throwable $e, Request $request) {
            if (! $request->is('api/*')) {
                return null;
            }

            // Some errors (419, 403 cross-origin) are thrown before SetLocale runs.
            Locale::apply($request);

            $response = match (true) {
                // Fortify's own lockout is a ValidationException with status 429.
                $e instanceof ValidationException && $e->status === 429 => Problem::response(
                    429, 'Too Many Requests', __('emailsquire.problem.too_many_requests'), 'too_many_requests',
                ),
                $e instanceof ValidationException => Problem::response(
                    $e->status,
                    'The given data was invalid.',
                    null,
                    'validation_failed',
                    ['errors' => $e->errors()],
                ),
                // One answer, so it tells nobody which: the token is missing, unknown (its user was deleted, say),
                // expired or revoked, its user is deactivated, or the setting no longer lets them have tokens.
                $e instanceof AuthenticationException && in_array('token', $e->guards(), true) => Problem::response(401, 'Unauthorized', __('emailsquire.api_tokens.invalid'), 'token_invalid'),
                $e instanceof AuthenticationException => Problem::response(401, 'Unauthorized', __('emailsquire.problem.unauthenticated'), 'unauthenticated'),
                $e instanceof Conflict && $e->retryAfter !== null => Problem::response(409, 'Conflict', $e->getMessage(), $e->errorCode, ['retry_after' => $e->retryAfter])
                    ->header('Retry-After', (string) $e->retryAfter),
                $e instanceof Conflict => Problem::response(409, 'Conflict', $e->getMessage(), $e->errorCode),
                $e instanceof ClaimRefused => Problem::response(
                    422,
                    'The given data was invalid.',
                    $e->getMessage(),
                    $e->errorCode,
                    ['errors' => [$e->field => [$e->getMessage()]]],
                ),
                $e instanceof PasskeyRefused => Problem::response(
                    422,
                    'The given data was invalid.',
                    $e->getMessage(),
                    $e->errorCode,
                    ['errors' => [$e->field => [$e->getMessage()]]],
                ),
                $e instanceof DomainLimitExceeded => Problem::response(
                    422,
                    'Domain limit reached',
                    $e->detail(),
                    'domain_limit',
                    ['errors' => [$e->field() => [$e->detail()]]],
                ),
                $e instanceof SchemaExtensionMissing => Problem::response(
                    422,
                    'The given data was invalid.',
                    $e->getMessage(),
                    'schema_extension_missing',
                    ['errors' => [$e->field => [$e->getMessage()]]],
                ),
                $e instanceof SelfServiceDisabled => Problem::response(403, 'Forbidden', __('emailsquire.portal.self_service_disabled'), 'self_service_disabled'),
                $e instanceof ApiTokensDisabled => Problem::response(403, 'Forbidden', __('emailsquire.api_tokens.disabled'), 'api_tokens_disabled'),
                $e instanceof ForwardingSensitive => Problem::response(403, 'Forbidden', __('emailsquire.api_tokens.forwarding_sensitive'), 'forwarding_sensitive'),
                $e instanceof InvitationInvalid => Problem::response(410, 'Gone', $e->detail(), 'invitation_invalid', ['state' => $e->state]),
                $e instanceof HttpResponseException => $e->getResponse(),
                $e instanceof HttpExceptionInterface => Problem::fromHttpException($e),
                default => Problem::response(500, 'Server Error', __('emailsquire.problem.server_error'), 'server_error'),
            };

            return $e instanceof HttpResponseException ? $response : Locale::vary($response);
        });
    })->create();
