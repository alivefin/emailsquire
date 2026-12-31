import { useEffect, useId, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { useTranslation } from 'react-i18next';
import { apiFetch } from '../../api/client';
import { ApiProblem, fieldErrors, isStepUpCancelled } from '../../api/problems';
import { queryKeys, type Json, type RequestJson } from '../../api/types';
import { Button } from '../../components/ui/Button';
import { cx } from '../../components/ui/cx';
import { Dialog } from '../../components/ui/Dialog';
import { labelClass } from '../../components/ui/fieldStyles';
import { Select } from '../../components/ui/Select';
import { TextInput } from '../../components/ui/TextInput';
import { useToast } from '../../components/ui/Toast';
import { useDomainNames } from '../../layout/useNavData';
import { errorText, useForgetOnPageHide } from '../domain/shared';
import { ABILITIES, ABILITY_KEYS, type Ability } from './apiTokens';

type Body = RequestJson<'/me/tokens', 'post'>;

const DAYS: Body['days'][] = [30, 90, 365];
const NAME_MAX = 60;
const DOMAINS_MAX = 200;
/** From this many domains on, the list gets a search field. */
const FILTER_FROM = 11;
/** The abilities the API refuses on a token limited to some domains. */
const NEEDS_ALL_DOMAINS: Ability[] = ['domains', 'blocked'];

const FIELDS = ['name', 'domains', 'abilities', 'days'] as const;
type Errors = Partial<Record<(typeof FIELDS)[number] | 'form', string>>;

/** No refusal but no answer either (lost connection, 5xx, unreadable body): the server may have made the token. */
const isUnanswered = (e: unknown) => !(e instanceof ApiProblem) || e.status >= 500;

/** What to focus after a refused submit, first in the form's order. */
const PROBLEMS = '[aria-invalid="true"], [data-invalid], [data-form-error]';

/** A 422's messages by form field; one about a list item (`abilities.1`) belongs to the list's field. */
function toErrors(e: unknown, fallback: string): Errors {
    const out: Errors = {};
    for (const [key, message] of Object.entries(fieldErrors(e))) {
        const field = FIELDS.find((f) => f === key.split('.')[0]);
        if (field !== undefined) out[field] ??= message;
    }
    return Object.keys(out).length > 0 ? out : { form: errorText(e, fallback) };
}

interface CreateApiTokenDialogProps {
    /** Closed without a token, or the page is going away. */
    onClose: () => void;
    /** The user has seen the token and pressed Done. */
    onDone: () => void;
}

/**
 * Creates an API token and shows it once. Mount it only while open: the plaintext lives in this component's
 * state and nowhere else, and leaves with it. Once the token is on screen only Done closes the dialog.
 */
export function CreateApiTokenDialog({ onClose, onDone }: CreateApiTokenDialogProps) {
    const { t } = useTranslation('profile');
    const queryClient = useQueryClient();
    const names = useDomainNames();
    const formId = useId();
    const [name, setName] = useState('');
    const [allDomains, setAllDomains] = useState(true);
    const [picked, setPicked] = useState<ReadonlySet<string>>(new Set());
    const [abilities, setAbilities] = useState<ReadonlySet<Ability>>(new Set<Ability>(['read']));
    const [days, setDays] = useState<Body['days']>(90);
    const [errors, setErrors] = useState<Errors>({});
    const [busy, setBusy] = useState(false);
    const [token, setToken] = useState<string | null>(null);
    const request = useRef<AbortController | null>(null);
    const form = useRef<HTMLFormElement>(null);
    const showProblem = useRef(false);

    // Leaving the page also closes a step-up dialog that waits for this request.
    useEffect(() => () => request.current?.abort(), []);
    useForgetOnPageHide(token !== null, onClose);

    // A long form can have its problem out of sight. Waits for `busy`: a disabled field takes no focus.
    useEffect(() => {
        if (busy || !showProblem.current) return;
        showProblem.current = false;
        form.current?.querySelector<HTMLElement>(PROBLEMS)?.focus();
    }, [errors, busy]);

    // Only domains still in the list: one that went away meanwhile must not be sent unseen.
    const domains = (names.data ?? []).map((d) => d.name).filter((d) => picked.has(d));

    function clearError(field: keyof Errors) {
        setErrors((prev) => ({ ...prev, [field]: undefined, form: undefined }));
    }

    function chooseReach(all: boolean) {
        setAllDomains(all);
        if (!all) setAbilities((prev) => new Set([...prev].filter((a) => !NEEDS_ALL_DOMAINS.includes(a))));
        clearError('domains');
        clearError('abilities');
    }

    function toggleDomain(domain: string) {
        setPicked((prev) => {
            const next = new Set(prev);
            if (!next.delete(domain)) next.add(domain);
            return next;
        });
        clearError('domains');
    }

    function toggleAbility(ability: Ability) {
        setAbilities((prev) => {
            const next = new Set(prev);
            if (!next.delete(ability)) next.add(ability);
            if (!next.has('forwarding')) next.delete('forwarding:sensitive');
            return next;
        });
        clearError('abilities');
    }

    function abilityNote(ability: Ability): string | undefined {
        if (!allDomains && NEEDS_ALL_DOMAINS.includes(ability)) return t('tokens.needsAllDomains');
        if (ability === 'forwarding:sensitive' && !abilities.has('forwarding')) return t('tokens.needsForwarding');
        return undefined;
    }

    async function create(e: FormEvent) {
        e.preventDefault();
        if (request.current !== null) return;
        const trimmed = name.trim();
        const missing: Errors = {};
        if (trimmed === '') missing.name = t('tokens.nameRequired');
        if (!allDomains && domains.length === 0) missing.domains = t('tokens.domainsRequired');
        setErrors(missing);
        if (Object.keys(missing).length > 0) {
            showProblem.current = true;
            return;
        }

        const controller = new AbortController();
        request.current = controller;
        setBusy(true);
        const json: Body = {
            name: trimmed,
            abilities: ABILITIES.filter((a) => abilities.has(a)),
            domains: allDomains ? 'all' : domains,
            days,
        };
        try {
            // Direct request, never a mutation: the answer holds the one-time token.
            const answer = await apiFetch<Json<'/me/tokens', 'post'>>('/me/tokens', { method: 'POST', json, signal: controller.signal });
            if (controller.signal.aborted) return;
            setToken(answer.token);
            void queryClient.invalidateQueries({ queryKey: queryKeys.apiTokens });
        } catch (err) {
            if (controller.signal.aborted || isStepUpCancelled(err)) return;
            const next: Errors = isUnanswered(err) ? { form: t('tokens.unanswered') } : toErrors(err, t('tokens.failed'));
            setErrors(next);
            showProblem.current = true;
            // Either list on screen may be out of date: a token may have been made, or the limit reached elsewhere.
            void queryClient.invalidateQueries({ queryKey: queryKeys.apiTokens });
            if (next.domains) void queryClient.invalidateQueries({ queryKey: queryKeys.domainNames });
        } finally {
            request.current = null;
            setBusy(false);
        }
    }

    if (token !== null) {
        return (
            <Dialog open onClose={() => {}} title={t('tokens.createdTitle')} footer={<Button variant="primary" onClick={onDone}>{t('tokens.done')}</Button>}>
                <NewToken token={token} />
            </Dialog>
        );
    }

    return (
        <Dialog
            open
            // Closing while the request is out would lose the token it answers.
            onClose={() => {
                if (!busy) onClose();
            }}
            title={t('tokens.createTitle')}
            footer={
                <>
                    <Button disabled={busy} onClick={onClose}>{t('cancel')}</Button>
                    <Button type="submit" form={formId} variant="primary" busy={busy}>{t('tokens.createConfirm')}</Button>
                </>
            }
        >
            <form ref={form} id={formId} noValidate onSubmit={(e) => void create(e)}>
                {/* What is sent is fixed at submit, so nothing may change while the request is out. */}
                <fieldset disabled={busy} className="flex min-w-0 flex-col gap-4">
                    <TextInput
                        label={t('tokens.name')}
                        hint={t('tokens.nameHint')}
                        autoComplete="off"
                        maxLength={NAME_MAX}
                        value={name}
                        error={errors.name}
                        onChange={(e) => {
                            setName(e.target.value);
                            clearError('name');
                        }}
                    />
                    <Group legend={t('tokens.domains')} error={errors.domains}>
                        <div className="flex flex-col gap-2">
                            <Reach checked={allDomains} label={t('tokens.allDomains')} hint={t('tokens.allDomainsHint')} onChoose={() => chooseReach(true)} />
                            <Reach checked={!allDomains} label={t('tokens.someDomains')} hint={t('tokens.someDomainsHint')} onChoose={() => chooseReach(false)} />
                        </div>
                        {!allDomains && <DomainPicker names={names} chosen={domains} onToggle={toggleDomain} />}
                    </Group>
                    <Group legend={t('tokens.abilities')} error={errors.abilities}>
                        <div className="flex flex-col gap-3">
                            {ABILITIES.map((ability) => {
                                const note = abilityNote(ability);
                                return (
                                    <AbilityOption
                                        key={ability}
                                        label={t(`tokens.ability.${ABILITY_KEYS[ability]}`)}
                                        hint={t(`tokens.abilityHint.${ABILITY_KEYS[ability]}`)}
                                        note={note}
                                        checked={abilities.has(ability)}
                                        disabled={ability === 'read' || note !== undefined}
                                        onToggle={() => toggleAbility(ability)}
                                    />
                                );
                            })}
                        </div>
                    </Group>
                    <Select
                        label={t('tokens.days')}
                        value={days}
                        error={errors.days}
                        onChange={(e) => {
                            setDays(DAYS.find((d) => String(d) === e.target.value) ?? 90);
                            clearError('days');
                        }}
                    >
                        {DAYS.map((d) => <option key={d} value={d}>{t('tokens.daysOption', { days: d })}</option>)}
                    </Select>
                    {errors.form !== undefined && <p role="alert" data-form-error tabIndex={-1} className="text-[12.5px] text-danger outline-none">{errors.form}</p>}
                </fieldset>
            </form>
        </Dialog>
    );
}

/** A named group of choices. Its error describes it and sits on top, in sight when the group gets the focus. */
function Group({ legend, error, children }: { legend: ReactNode; error?: string; children: ReactNode }) {
    const id = useId();
    return (
        <fieldset
            tabIndex={-1}
            data-invalid={error ? true : undefined}
            aria-describedby={error ? id : undefined}
            className="min-w-0 rounded-md outline-none focus-visible:ring-2 focus-visible:ring-teal/40"
        >
            <legend className={labelClass}>{legend}</legend>
            {error && <p id={id} role="alert" className="mb-1.5 text-[12.5px] text-danger">{error}</p>}
            {children}
        </fieldset>
    );
}

function Reach({ checked, label, hint, onChoose }: { checked: boolean; label: string; hint: string; onChoose: () => void }) {
    const id = useId();
    return (
        <label className={cx('flex cursor-pointer items-start gap-2.5 rounded-md border px-3 py-2.5', checked ? 'border-teal bg-tint' : 'border-line-strong')}>
            <input
                type="radio"
                name="reach"
                checked={checked}
                onChange={onChoose}
                // The hint sits in the label so that a click on it chooses too, but only the label names the choice.
                aria-labelledby={`${id}-label`}
                aria-describedby={`${id}-hint`}
                className="mt-0.5 size-4 flex-none accent-teal"
            />
            <span className="min-w-0">
                <span id={`${id}-label`} className="block font-semibold text-ink">{label}</span>
                <span id={`${id}-hint`} className="block text-[12.5px] text-muted">{hint}</span>
            </span>
        </label>
    );
}

interface AbilityOptionProps {
    label: string;
    hint: string;
    /** Why it can't be chosen now. */
    note?: string;
    checked: boolean;
    disabled: boolean;
    onToggle: () => void;
}

function AbilityOption({ label, hint, note, checked, disabled, onToggle }: AbilityOptionProps) {
    const id = useId();
    return (
        <div className="flex items-start gap-2.5">
            <input
                id={id}
                type="checkbox"
                checked={checked}
                disabled={disabled}
                onChange={onToggle}
                aria-describedby={note ? `${id}-hint ${id}-note` : `${id}-hint`}
                className="mt-0.5 size-4 flex-none accent-teal"
            />
            <div className="min-w-0">
                <label htmlFor={id} className={cx('block font-semibold', note ? 'text-muted' : 'text-ink')}>{label}</label>
                <p id={`${id}-hint`} className="text-[12.5px] text-muted">{hint}</p>
                {note && <p id={`${id}-note`} className="text-[12.5px] font-semibold text-body">{note}</p>}
            </div>
        </div>
    );
}

interface DomainPickerProps {
    names: ReturnType<typeof useDomainNames>;
    chosen: string[];
    onToggle: (domain: string) => void;
}

/** The user's domains as checkboxes. Filtering never hides a chosen one. */
function DomainPicker({ names, chosen, onToggle }: DomainPickerProps) {
    const { t } = useTranslation('profile');
    const [filter, setFilter] = useState('');
    const limitId = useId();

    if (names.data === undefined) {
        if (!names.isError) return <p role="status" className="mt-2 text-[13px] text-muted">{t('tokens.domainsLoading')}</p>;
        return (
            <div className="mt-2">
                <p role="alert" className="text-[13px] text-danger">{errorText(names.error, t('tokens.failed'))}</p>
                <Button size="sm" className="mt-2" onClick={() => void names.refetch()}>{t('tokens.retry')}</Button>
            </div>
        );
    }
    if (names.data.length === 0) return <p className="mt-2 text-[13px] text-body">{t('tokens.domainsNone')}</p>;

    const wanted = filter.trim().toLowerCase();
    const shown = names.data.filter((d) => chosen.includes(d.name) || d.name.includes(wanted) || d.unicode_name.toLowerCase().includes(wanted));
    const full = chosen.length >= DOMAINS_MAX;

    return (
        <div className="mt-3">
            {names.data.length >= FILTER_FROM && (
                <TextInput
                    label={t('tokens.domainsFilter')}
                    type="search"
                    autoComplete="off"
                    className="mb-2"
                    value={filter}
                    onChange={(e) => setFilter(e.target.value)}
                    // Enter here looks for a domain; it must not create the token.
                    onKeyDown={(e) => {
                        if (e.key === 'Enter') e.preventDefault();
                    }}
                />
            )}
            <div className="max-h-52 overflow-y-auto rounded-md border border-line-strong px-3 py-2">
                {shown.length === 0 && <p className="text-[13px] text-muted">{t('tokens.domainsNoMatch')}</p>}
                {shown.map((d) => {
                    const checked = chosen.includes(d.name);
                    const disabled = full && !checked;
                    return (
                        <label key={d.name} className={cx('flex items-start gap-2.5 py-1 max-md:py-2.5', disabled ? 'text-muted' : 'cursor-pointer text-ink')}>
                            <input
                                type="checkbox"
                                checked={checked}
                                disabled={disabled}
                                aria-describedby={disabled ? limitId : undefined}
                                onChange={() => onToggle(d.name)}
                                className="mt-0.5 size-4 flex-none accent-teal"
                            />
                            <span className="min-w-0 wrap-anywhere">{d.unicode_name}</span>
                        </label>
                    );
                })}
            </div>
            <p aria-live="polite" className="mt-1 text-[12.5px] text-muted">{t('tokens.domainsChosen', { count: chosen.length })}</p>
            {full && <p id={limitId} className="text-[12.5px] text-body">{t('tokens.domainsLimit')}</p>}
        </div>
    );
}

/** The new token with Copy. It gets the plaintext from the dialog's state and stores nothing. */
function NewToken({ token }: { token: string }) {
    const { t } = useTranslation('profile');
    const toast = useToast();
    const headingId = useId();
    const heading = useRef<HTMLHeadingElement>(null);
    const [copied, setCopied] = useState(false);

    useEffect(() => {
        heading.current?.focus();
    }, []);

    async function copy() {
        try {
            await navigator.clipboard.writeText(token);
            setCopied(true);
        } catch {
            toast.show({ kind: 'danger', text: t('copyFailed') });
        }
    }

    return (
        <div role="group" aria-labelledby={headingId} className="rounded-[10px] border border-warn-line bg-warn-bg p-4">
            <h3 id={headingId} ref={heading} tabIndex={-1} className="text-[15px] font-bold text-ink outline-none">{t('tokens.createdHeading')}</h3>
            <p className="mt-1 text-[13px] text-body">{t('tokens.createdText')}</p>
            <div className="mt-3 flex items-stretch gap-2 max-md:flex-col">
                <code className="block min-w-0 flex-1 rounded-md border border-line bg-white px-3 py-2 font-mono text-[13.5px] wrap-anywhere text-ink select-all">{token}</code>
                <Button variant="dark" size="lg" className="min-w-[84px]" onClick={() => void copy()}>{copied ? t('tokens.copied') : t('tokens.copy')}</Button>
            </div>
        </div>
    );
}
