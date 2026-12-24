import type { RequestJson } from '../../api/types';

/** What a token may do, as the API names it. */
export type Ability = RequestJson<'/me/tokens', 'post'>['abilities'][number];

/** Every ability, in the API's own order. */
export const ABILITIES: Ability[] = ['read', 'mailboxes', 'forwarding', 'forwarding:sensitive', 'domains', 'blocked'];

/** Catalogue keys under `profile:tokens.ability` (a colon would read as a namespace). */
export const ABILITY_KEYS: Record<Ability, string> = {
    read: 'read',
    mailboxes: 'mailboxes',
    forwarding: 'forwarding',
    'forwarding:sensitive': 'forwardingSensitive',
    domains: 'domains',
    blocked: 'blocked',
};
