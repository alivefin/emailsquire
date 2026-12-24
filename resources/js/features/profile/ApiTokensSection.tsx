import { useId, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useTranslation } from 'react-i18next';
import { apiFetch } from '../../api/client';
import { ApiProblem } from '../../api/problems';
import { queryKeys, type Json } from '../../api/types';
import { Button } from '../../components/ui/Button';
import { ConfirmDialog } from '../../components/ui/ConfirmDialog';
import { useToast } from '../../components/ui/Toast';
import { useLocale } from '../../i18n';
import { useDomainNames } from '../../layout/useNavData';
import { formatDate } from '../../lib/format';
import { errorText } from '../domain/shared';
import { ABILITIES, ABILITY_KEYS } from './apiTokens';
import { CreateApiTokenDialog } from './CreateApiTokenDialog';
import { ProfileSection } from './ProfileSection';

type ApiToken = Json<'/me/tokens', 'get'>['data'][number];

/** ApiTokens::LIMIT on the server. */
const TOKEN_LIMIT = 10;
const SOON_MS = 7 * 86_400_000;
/** A longer list of domains is folded behind its count. */
const DOMAINS_INLINE = 5;

/**
 * The user's API tokens: list, create, revoke. The query holds metadata only, never a token.
 *
 * When the server's setting doesn't cover the user (`allowed` false), only tokens they still have are shown, to be
 * revoked: those would work again if the setting came back. Without any there is no section, also while that is
 * not known yet or the server doesn't say.
 */
export function ApiTokensSection({ allowed }: { allowed: boolean }) {
    const { t } = useTranslation('profile');
    const queryClient = useQueryClient();
    const toast = useToast();
    const list = useQuery({ queryKey: queryKeys.apiTokens, queryFn: ({ signal }) => apiFetch<Json<'/me/tokens', 'get'>>('/me/tokens', { signal }) });
    const [creating, setCreating] = useState(false);
    const [revoking, setRevoking] = useState<ApiToken | null>(null);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState<string | undefined>();
    const sending = useRef(false);
    const section = useRef<HTMLElement>(null);
    const limitId = useId();
    const tokens = list.data?.data ?? [];
    const full = tokens.length >= TOKEN_LIMIT;

    async function revoke(token: ApiToken) {
        if (sending.current) return;
        sending.current = true;
        setBusy(true);
        setError(undefined);
        try {
            await apiFetch(`/me/tokens/${token.id}`, { method: 'DELETE' }).catch((err: unknown) => {
                // Already revoked or expired: it works no more, which is what was asked for.
                if (!(err instanceof ApiProblem && err.status === 404)) throw err;
            });
            // The row and its button go away, so the focus can't return there.
            section.current?.focus();
            setRevoking(null);
            toast.show({ kind: 'success', text: t('tokens.revoked') });
            void queryClient.invalidateQueries({ queryKey: queryKeys.apiTokens });
        } catch (err) {
            setError(errorText(err, t('tokens.failed')));
        } finally {
            sending.current = false;
            setBusy(false);
        }
    }

    if (!allowed && tokens.length === 0) return null;

    return (
        <ProfileSection ref={section} focusable title={t('tokens.title')} subtitle={allowed ? t('tokens.text') : undefined}>
            {!allowed && <p className="mb-4 text-[13.5px] text-body">{t('tokens.turnedOff')}</p>}
            {list.isPending && <p role="status" className="text-[13px] text-muted">{t('tokens.loading')}</p>}
            {list.isError && (
                <div>
                    <p role="alert" className="text-[13px] text-danger">{errorText(list.error, t('tokens.failed'))}</p>
                    <Button className="mt-2" onClick={() => void list.refetch()}>{t('tokens.retry')}</Button>
                </div>
            )}
            {list.isSuccess && tokens.length === 0 && <p className="text-[13.5px] text-body">{t('tokens.empty')}</p>}
            {tokens.length > 0 && (
                <ul aria-label={t('tokens.title')} className="divide-y divide-line">
                    {tokens.map((token) => (
                        <li key={token.id} className="flex flex-wrap items-start justify-between gap-3 py-3 first:pt-0">
                            <TokenDetails token={token} />
                            <Button
                                size="sm"
                                variant="danger"
                                aria-label={t('tokens.revokeNamed', { name: token.name })}
                                onClick={() => {
                                    setError(undefined);
                                    setRevoking(token);
                                }}
                            >
                                {t('tokens.revoke')}
                            </Button>
                        </li>
                    ))}
                </ul>
            )}
            {allowed && (
                <>
                    <Button
                        className="mt-3"
                        variant="primary"
                        disabled={list.isPending || list.isError || full}
                        aria-describedby={full ? limitId : undefined}
                        onClick={() => setCreating(true)}
                    >
                        {t('tokens.create')}
                    </Button>
                    {full && <p id={limitId} className="mt-2 text-[13px] text-muted">{t('tokens.limit')}</p>}
                </>
            )}
            {creating && (
                <CreateApiTokenDialog
                    onClose={() => {
                        setCreating(false);
                        // A request that got no answer may have made a token after the last look.
                        void queryClient.invalidateQueries({ queryKey: queryKeys.apiTokens });
                    }}
                    onDone={() => {
                        // Not the button: it is disabled if this was the last token allowed.
                        section.current?.focus();
                        setCreating(false);
                    }}
                />
            )}
            {revoking !== null && (
                <ConfirmDialog
                    tone="danger"
                    title={t('tokens.revokeTitle')}
                    confirm={t('tokens.revokeConfirm')}
                    cancel={t('cancel')}
                    busy={busy}
                    error={error}
                    onClose={() => {
                        if (!sending.current) setRevoking(null);
                    }}
                    onConfirm={() => void revoke(revoking)}
                >
                    <span className="wrap-anywhere">{t('tokens.revokeBody', { name: revoking.name })}</span>
                </ConfirmDialog>
            )}
        </ProfileSection>
    );
}

function TokenDetails({ token }: { token: ApiToken }) {
    const { t } = useTranslation('profile');
    const locale = useLocale();
    const names = useDomainNames();
    const abilities = ABILITIES.filter((a) => token.abilities.includes(a)).map((a) => t(`tokens.ability.${ABILITY_KEYS[a]}`));
    const left = new Date(token.expires_at).getTime() - Date.now();
    const expiry = left <= 0 ? 'expired' : left <= SOON_MS ? 'expiresSoon' : 'expires';

    return (
        <div className="min-w-0 flex-1 basis-[240px] text-[12.5px] text-muted">
            <p className="text-[13.5px] font-semibold wrap-anywhere text-ink">{token.name}</p>
            <p className="mt-1">
                {t('tokens.endsIn')} <span className="font-mono text-body">{token.last_four}</span>
            </p>
            <p>{t('tokens.abilitiesLine', { abilities: abilities.join(', ') })}</p>
            <TokenDomains domains={token.domains === 'all' ? 'all' : token.domains.map((d) => names.data?.find((n) => n.name === d)?.unicode_name ?? d)} />
            <p className={expiry === 'expires' ? undefined : 'font-semibold text-warn'}>
                {t(`tokens.${expiry}`, { date: formatDate(token.expires_at, locale) })}
            </p>
            <p>{token.last_used_at ? t('tokens.lastUsed', { date: formatDate(token.last_used_at, locale) }) : t('tokens.neverUsed')}</p>
        </div>
    );
}

function TokenDomains({ domains }: { domains: 'all' | string[] }) {
    const { t } = useTranslation('profile');
    if (domains === 'all') return <p>{t('tokens.domainsLine', { domains: t('tokens.allDomains') })}</p>;
    if (domains.length === 0) return <p className="font-semibold text-warn">{t('tokens.domainsGone')}</p>;
    if (domains.length <= DOMAINS_INLINE) return <p className="wrap-anywhere">{t('tokens.domainsLine', { domains: domains.join(', ') })}</p>;
    return (
        <details>
            <summary className="cursor-pointer">{t('tokens.domainsLine', { domains: domains.length })}</summary>
            <p className="wrap-anywhere">{domains.join(', ')}</p>
        </details>
    );
}
