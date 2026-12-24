<?php

namespace App\Http\Requests;

use App\Auth\ApiTokens;
use App\Auth\DomainAccess;
use App\MailServer\Exceptions\ApiTokensDisabled;
use App\MailServer\Models\Domain;
use App\Models\ApiToken;
use App\Models\User;
use Illuminate\Foundation\Http\FormRequest;
use Illuminate\Validation\Rule;
use Illuminate\Validation\Validator;

class StoreApiTokenRequest extends FormRequest
{
    public const MAX_DOMAINS = 200;

    /** @var list<Domain>|null */
    private ?array $domains = null;

    /**
     * Whether the user may have tokens at all comes before validation: someone who may have none
     * learns that, not what is wrong with their body.
     */
    public function authorize(): bool
    {
        $user = $this->user();
        if (! $user instanceof User || ! app(ApiTokens::class)->allowedFor($user)) {
            throw new ApiTokensDisabled;
        }

        return true;
    }

    /** @return array<string, list<mixed>> */
    public function rules(): array
    {
        return [
            /** A name to tell the token apart, 1–60 characters of plain text (no control or format characters). */
            'name' => ['required', 'string', 'min:1', 'max:60', 'regex:/\A[^\p{C}]+\z/u'],
            /** What the token may do besides reading, which it always may: a list of `mailboxes`, `forwarding`, `forwarding:sensitive` (needs `forwarding`), `domains` and `blocked` (both need `"all"` domains). */
            'abilities' => ['present', 'array'],
            'abilities.*' => ['string', Rule::in(ApiToken::ABILITIES)],
            /** `"all"` or 1–200 distinct names of domains the user may reach. */
            'domains' => ['required'],
            /** How long the token lasts: 30, 90 or 365 days. */
            'days' => ['required', 'integer', Rule::in([30, 90, 365])],
        ];
    }

    /** @return array{0: callable(Validator): void} */
    public function after(): array
    {
        return [function (Validator $validator): void {
            $this->checkDomains($validator);
            $this->checkAbilities($validator);
        }];
    }

    /** @return list<string> */
    public function abilities(): array
    {
        return array_values(array_unique(array_filter($this->array('abilities'), is_string(...))));
    }

    /** @return list<Domain>|null null: all domains */
    public function domainList(): ?array
    {
        return $this->domains;
    }

    public function days(): int
    {
        return $this->integer('days');
    }

    private function checkDomains(Validator $validator): void
    {
        // A missing, null or empty `domains` already has its message from `required`.
        if ($validator->errors()->has('domains')) {
            return;
        }
        $domains = $this->input('domains');
        if ($domains === 'all') {
            return;
        }
        $user = $this->user();
        if (! is_array($domains) || ! array_is_list($domains) || $domains === [] || count($domains) > self::MAX_DOMAINS
            || ! $user instanceof User || array_filter($domains, fn (mixed $d): bool => ! is_string($d)) !== []) {
            $validator->errors()->add('domains', __('emailsquire.api_tokens.domains_invalid', ['max' => self::MAX_DOMAINS]));

            return;
        }

        // Out of scope and nonexistent are one answer: a name must not reveal a domain the user can't see.
        $scope = app(DomainAccess::class)->scope($user);
        $found = [];
        foreach ($domains as $name) {
            $domain = Domain::named($name);
            if ($domain === null || ! $scope->allows($domain->id)) {
                $validator->errors()->add('domains', __('emailsquire.api_tokens.domains_unknown'));

                return;
            }
            if (isset($found[$domain->id])) {
                $validator->errors()->add('domains', __('emailsquire.api_tokens.domains_invalid', ['max' => self::MAX_DOMAINS]));

                return;
            }
            $found[$domain->id] = $domain;
        }
        $this->domains = array_values($found);
    }

    private function checkAbilities(Validator $validator): void
    {
        if ($validator->errors()->has('abilities') || $validator->errors()->has('abilities.*')) {
            return;
        }
        $abilities = $this->abilities();
        if (in_array('forwarding:sensitive', $abilities, true) && ! in_array('forwarding', $abilities, true)) {
            $validator->errors()->add('abilities', __('emailsquire.api_tokens.sensitive_needs_forwarding'));
        }
        if (! $validator->errors()->has('domains') && $this->input('domains') !== 'all' && array_intersect(['domains', 'blocked'], $abilities) !== []) {
            $validator->errors()->add('abilities', __('emailsquire.api_tokens.needs_all_domains'));
        }
    }
}
