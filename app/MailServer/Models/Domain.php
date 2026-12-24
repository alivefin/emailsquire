<?php

namespace App\MailServer\Models;

use App\Auth\DomainAccess;
use App\MailServer\Address\AddressNormalizer;
use App\MailServer\Address\InvalidAddress;
use App\MailServer\GuideSchema;
use App\MailServer\Queries\MailboxLookup;
use App\Models\User;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\HasMany;

/**
 * @property int $id
 * @property string $name
 */
class Domain extends Model
{
    public $timestamps = false;

    protected $guarded = ['*'];

    public function getTable(): string
    {
        return GuideSchema::table('virtual_domains');
    }

    public function getRouteKeyName(): string
    {
        return 'name';
    }

    /** Routes carry the domain name, in any case or as IDN; a malformed one is simply not found. */
    public function resolveRouteBinding($value, $field = null): ?Model
    {
        $ascii = self::asciiName($value);

        return $ascii === null ? null : $this->newQuery()->where($field ?? 'name', $ascii)->first();
    }

    /** The domain named $name (ASCII or unicode, any case); null when there is none or the name is malformed. */
    public static function named(mixed $name): ?self
    {
        $ascii = self::asciiName($name);

        return $ascii === null ? null : self::query()->where('name', $ascii)->first();
    }

    /**
     * Of the domains remembered by id and name ($names: id => name), those that are still the same: the
     * guide row has that id and, in any case, that name. A deleted domain, one created again under its old
     * name and an id reused for another domain are left out. $names' order is kept.
     *
     * @param  array<int, string>  $names
     * @return array<int, string> id => the name as the guide has it now
     */
    public static function unchanged(array $names): array
    {
        if ($names === []) {
            return [];
        }

        $now = [];
        foreach (self::query()->whereIn('id', array_keys($names))->get(['id', 'name']) as $domain) {
            $now[$domain->id] = $domain->name;
        }

        $unchanged = [];
        foreach ($names as $id => $name) {
            if (isset($now[$id]) && strtolower($now[$id]) === strtolower($name)) {
                $unchanged[$id] = $now[$id];
            }
        }

        return $unchanged;
    }

    private static function asciiName(mixed $name): ?string
    {
        try {
            return app(AddressNormalizer::class)->domain(is_scalar($name) ? (string) $name : '')->ascii;
        } catch (InvalidAddress) {
            return null;
        }
    }

    /** Scoped binding: `{mailbox}` is the local part, and only this domain's own mailbox matches. */
    public function resolveChildRouteBinding($childType, $value, $field): ?Model
    {
        if ($childType !== 'mailbox') {
            return parent::resolveChildRouteBinding($childType, $value, $field);
        }

        try {
            $normalizer = app(AddressNormalizer::class);
            $address = $normalizer->addressIn(is_scalar($value) ? (string) $value : '', $normalizer->domain($this->name));
        } catch (InvalidAddress) {
            return null;
        }

        return app(MailboxLookup::class)->inDomain($this, $address);
    }

    /**
     * The domains $user has a role on (DomainAccess).
     *
     * @param  Builder<self>  $query
     */
    public function scopeVisibleTo(Builder $query, User $user): void
    {
        app(DomainAccess::class)->scope($user)->constrain($query, $this->qualifyColumn('id'));
    }

    /** @return HasMany<Mailbox, $this> */
    public function mailboxes(): HasMany
    {
        return $this->hasMany(Mailbox::class, 'domain_id');
    }

    /** @return HasMany<Alias, $this> */
    public function aliases(): HasMany
    {
        return $this->hasMany(Alias::class, 'domain_id');
    }
}
