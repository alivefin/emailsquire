import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, fireEvent, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Outlet } from 'react-router';
import { queryKeys } from '../../api/types';
import { StepUpDialog } from '../../components/StepUpDialog';
import { setLocale } from '../../i18n';
import { renderRoutes, testQueryClient } from '../../test/routing';
import { ProfilePage } from './ProfilePage';

const ME = {
    id: 1, name: 'Anna', email: 'anna@example.org', is_server_admin: true, locale: 'en', second_factor: true,
    passkeys: 0, two_factor: { enabled: true, confirmed: false, recovery_codes_left: 8 }, two_factor_required: true,
    capabilities: { schema_extension: { receiving: false, sendonly: false }, catch_all: false, api_tokens: true },
};
const DAY = 86_400_000;
const inDays = (days: number) => new Date(Date.now() + days * DAY).toISOString();
const PLAIN = 'esq_Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyYmF';

interface Row {
    id: number; name: string; last_four: string; abilities: string[]; domains: 'all' | string[];
    created_at: string | null; expires_at: string; last_used_at: string | null;
}
const row = (over: Partial<Row> = {}): Row => ({
    id: 7, name: 'Laptop', last_four: 'aB3_', abilities: ['read', 'forwarding'], domains: 'all',
    created_at: '2026-10-10T09:00:00Z', expires_at: inDays(60), last_used_at: null, ...over,
});
const NAMES = [
    { name: 'example.org', unicode_name: 'example.org', mailbox_count: 1, role: 'admin' },
    { name: 'xn--hydd-loa.fi', unicode_name: 'häydä.fi', mailbox_count: 1, role: 'admin' },
];

const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status });
const problem = (status: number, code: string, extra: Record<string, unknown> = {}) => reply({ status, title: 'T', code, ...extra }, status);

let tokens: Row[];
let names: unknown[];
/** Answers for the next requests to `METHOD /path`, before the normal ones; an Error is a lost connection. */
let queued: Record<string, (Response | Promise<Response> | Error)[]>;
let fetchMock: ReturnType<typeof vi.fn>;

beforeEach(() => {
    tokens = [];
    names = NAMES;
    queued = {};
    fetchMock = vi.fn((url: string, init: RequestInit) => {
        const path = url.replace('/api/v1', '');
        const key = `${init.method} ${path}`;
        const next = queued[key]?.shift();
        if (next instanceof Error) return Promise.reject(next);
        if (next !== undefined) return Promise.resolve(next);
        if (key === 'GET /me') return Promise.resolve(reply(ME));
        if (key === 'GET /me/passkeys') return Promise.resolve(reply({ data: [] }));
        if (key === 'GET /me/tokens') return Promise.resolve(reply({ data: tokens }));
        if (key === 'GET /domains/names') return Promise.resolve(reply({ data: names }));
        if (['POST /auth/confirm-password', 'POST /auth/logout-all', 'PUT /me/password'].includes(key)) {
            return Promise.resolve(new Response(null, { status: 204 }));
        }
        if (key === 'POST /me/tokens') {
            const body = JSON.parse(init.body as string) as Pick<Row, 'name' | 'abilities' | 'domains'> & { days: number };
            const made = row({ id: 8, name: body.name, last_four: PLAIN.slice(-4), abilities: body.abilities, domains: body.domains, expires_at: inDays(body.days) });
            tokens = [made, ...tokens];
            return Promise.resolve(reply({ token: PLAIN, api_token: made }, 201));
        }
        if (key === 'DELETE /me/tokens/7') {
            tokens = tokens.filter((token) => token.id !== 7);
            return Promise.resolve(new Response(null, { status: 204 }));
        }
        return Promise.reject(new Error(`unexpected ${key}`));
    });
    vi.stubGlobal('fetch', fetchMock);
    document.cookie = 'XSRF-TOKEN=t; path=/';
});
afterEach(() => vi.unstubAllGlobals());

function setup(me: unknown = ME) {
    const client = testQueryClient();
    client.setQueryData(queryKeys.me, me);
    const user = userEvent.setup();
    const routes = [{ element: <><Outlet /><StepUpDialog /></>, children: [{ path: '/profile', element: <ProfilePage /> }] }];
    return { ...renderRoutes(routes, '/profile', client), user };
}
type User = ReturnType<typeof userEvent.setup>;

const requests = (key: string) =>
    fetchMock.mock.calls.filter(([url, init]) => `${(init as RequestInit).method} ${(url as string).replace('/api/v1', '')}` === key);
const sentBodies = () => requests('POST /me/tokens').map(([, init]) => JSON.parse((init as RequestInit).body as string) as unknown);
function cacheText(client: ReturnType<typeof testQueryClient>) {
    const queries = client.getQueryCache().getAll().map((q) => [q.queryKey, q.state]);
    return JSON.stringify([queries, client.getMutationCache().getAll().map((m) => m.state)]);
}
const section = () => screen.findByRole('region', { name: 'API tokens' });
const createButton = async () => within(await section()).findByRole('button', { name: 'Create a token' });

async function openCreate(user: User) {
    const button = await createButton();
    await waitFor(() => expect(button).toBeEnabled());
    await user.click(button);
    return screen.getByRole('dialog', { name: 'Create an API token' });
}
const box = (dialog: HTMLElement, name: string) => within(dialog).getByRole('checkbox', { name });
/** Someone the server's setting doesn't cover: they may have no new tokens, and their old ones don't work. */
const OFF = { ...ME, capabilities: { ...ME.capabilities, api_tokens: false } };
/** The section goes away under the user without a change of path, which would close every dialog by itself. */
async function dropSection(client: ReturnType<typeof testQueryClient>) {
    client.setQueryData(queryKeys.me, { ...ME, second_factor: false });
    // `hidden`: an open dialog doesn't matter here.
    await waitFor(() => expect(screen.queryByRole('region', { name: 'API tokens', hidden: true })).not.toBeInTheDocument());
}
const submit = (user: User, dialog: HTMLElement) => user.click(within(dialog).getByRole('button', { name: 'Create token' }));
function describedBy(el: HTMLElement) {
    return (el.getAttribute('aria-describedby') ?? '').split(' ').map((id) => document.getElementById(id)?.textContent ?? '').join(' ');
}

describe('API tokens section', () => {
    it('is absent while two-factor must be set up first, as the server refuses the list then', async () => {
        setup({ ...ME, second_factor: false });
        expect(await screen.findByRole('region', { name: 'Passkeys' })).toBeInTheDocument();
        expect(screen.queryByRole('region', { name: 'API tokens' })).not.toBeInTheDocument();
        expect(requests('GET /me/tokens')).toHaveLength(0);
    });

    it('lists name, last four, permissions, domains, expiry and last use', async () => {
        tokens = [
            row({ name: '<b>Laptop</b>', expires_at: '2099-03-04T09:00:00Z' }),
            row({ id: 9, name: 'Server', abilities: ['read'], domains: ['example.org', 'xn--hydd-loa.fi'], last_used_at: '2026-10-11T09:00:00Z' }),
        ];
        setup();
        const items = await within(await section()).findAllByRole('listitem');
        expect(items).toHaveLength(2);
        expect(items[0]).toHaveTextContent('<b>Laptop</b>');
        expect(items[0]!.querySelector('b')).toBeNull();
        expect(items[0]).toHaveTextContent('Ends in aB3_');
        expect(items[0]).toHaveTextContent('Permissions: Read, Forwarding');
        expect(items[0]).toHaveTextContent('Domains: All domains');
        expect(items[0]).toHaveTextContent('Expires: Mar 4, 2099');
        expect(items[0]).toHaveTextContent('Never used');
        await waitFor(() => expect(items[1]).toHaveTextContent('Domains: example.org, häydä.fi'));
        expect(items[1]).toHaveTextContent('Last used: Oct 11, 2026');
        expect(items[1]).not.toHaveTextContent('Never used');
    });

    it('says when a token expires soon, has expired or reaches no domain any more', async () => {
        tokens = [
            row({ id: 1, name: 'Soon', expires_at: inDays(3) }),
            row({ id: 2, name: 'Past', expires_at: inDays(-1) }),
            row({ id: 3, name: 'Gone', domains: [] }),
        ];
        setup();
        const items = await within(await section()).findAllByRole('listitem');
        expect(items[0]).toHaveTextContent('Expires soon:');
        expect(items[1]).toHaveTextContent('Expired:');
        expect(items[2]).toHaveTextContent("The domains chosen for this token are gone, so it can't reach any domain.");
        expect(items[2]).not.toHaveTextContent('All domains');
        expect(items[2]).not.toHaveTextContent('Expires soon:');
    });

    it('folds a long list of domains behind its count', async () => {
        tokens = [row({ domains: Array.from({ length: 12 }, (_, i) => `d${i}.example`) })];
        setup();
        const item = await within(await section()).findByRole('listitem');
        const summary = within(item).getByText('Domains: 12');
        expect(summary.closest('details')).not.toHaveAttribute('open');
        expect(item).toHaveTextContent('d11.example');
    });

    it('shows a failed list with a retry and no way to create', async () => {
        queued['GET /me/tokens'] = [problem(500, 'server_error', { detail: 'Broken.' })];
        const { user } = setup();
        expect(await within(await section()).findByRole('alert')).toHaveTextContent('Broken.');
        expect(await createButton()).toBeDisabled();
        await user.click(within(await section()).getByRole('button', { name: 'Retry' }));
        expect(await screen.findByText('You have no API tokens.')).toBeInTheDocument();
        expect(await createButton()).toBeEnabled();
    });

    it('disables creating at ten tokens and says why', async () => {
        tokens = Array.from({ length: 10 }, (_, i) => row({ id: 20 + i, name: `T${i}` }));
        setup();
        expect(await screen.findByText('T9')).toBeInTheDocument();
        const button = await createButton();
        expect(button).toBeDisabled();
        expect(describedBy(button)).toBe('You can have at most 10 API tokens. Revoke one before creating another.');
    });
});

describe('API tokens section when tokens are turned off for the user', () => {
    /** The list has been answered and drawn, whatever came of it. */
    const settled = (client: ReturnType<typeof testQueryClient>) => waitFor(() => {
        expect(client.getQueryState(queryKeys.apiTokens)?.fetchStatus).toBe('idle');
        expect(client.getQueryState(queryKeys.apiTokens)?.status).not.toBe('pending');
    });
    const sectionNow = () => screen.queryByRole('region', { name: 'API tokens' });

    it.each([
        ['en', "API tokens are turned off for your account on this server, so these tokens don't work now, but they would work again if an administrator allowed them: revoke the ones you don't need."],
        ['fi', 'API-tunnukset eivät ole käytössä tililläsi tällä palvelimella, joten nämä tunnukset eivät nyt toimi, mutta ne toimisivat taas, jos ylläpitäjä sallisi ne: poista käytöstä ne, joita et tarvitse.'],
    ] as const)('lists the tokens that are left and says in %s that they do not work now', async (locale, text) => {
        await setLocale(locale);
        const fi = locale === 'fi';
        tokens = [row(), row({ id: 9, name: 'Server' })];
        setup({ ...OFF, locale });
        const region = await screen.findByRole('region', { name: fi ? 'API-tunnukset' : 'API tokens' });
        expect(within(region).getAllByRole('listitem')).toHaveLength(2);
        expect(region).toHaveTextContent(text);
        expect(within(region).getByRole('button', { name: fi ? 'Poista Laptop käytöstä' : 'Revoke Laptop' })).toBeInTheDocument();
        expect(within(region).queryByRole('button', { name: fi ? 'Luo API-tunnus' : 'Create a token' })).not.toBeInTheDocument();
        // It would invite the user to something they can't do.
        expect(region).not.toHaveTextContent(fi ? 'Anna skriptien' : 'Let scripts');
    });

    it('does not speak of a limit at ten tokens', async () => {
        tokens = Array.from({ length: 10 }, (_, i) => row({ id: 20 + i, name: `T${i}` }));
        setup(OFF);
        expect(within(await section()).getAllByRole('listitem')).toHaveLength(10);
        expect(screen.queryByText(/You can have at most 10 API tokens/)).not.toBeInTheDocument();
    });

    it('revokes them, and goes away with the last one', async () => {
        tokens = [row()];
        const { user } = setup(OFF);
        await user.click(await screen.findByRole('button', { name: 'Revoke Laptop' }));
        await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Revoke token' }));
        await waitFor(() => expect(sectionNow()).not.toBeInTheDocument());
        expect(requests('DELETE /me/tokens/7')).toHaveLength(1);
        expect(screen.getByText('API token revoked.')).toBeInTheDocument();
        expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    });

    it('is absent without tokens', async () => {
        const { client } = setup(OFF);
        await settled(client);
        expect(sectionNow()).not.toBeInTheDocument();
        expect(screen.getByRole('region', { name: 'Passkeys' })).toBeInTheDocument();
    });

    it('is absent while the list loads', async () => {
        let answer: (r: Response) => void = () => {};
        queued['GET /me/tokens'] = [new Promise<Response>((resolve) => { answer = resolve; })];
        setup(OFF);
        await waitFor(() => expect(requests('GET /me/tokens')).toHaveLength(1));
        expect(sectionNow()).not.toBeInTheDocument();
        expect(screen.queryByText('Loading API tokens…')).not.toBeInTheDocument();
        answer(reply({ data: [row()] }));
        expect(await section()).toHaveTextContent('Laptop');
    });

    it('is absent, without an error, when the server refuses the list', async () => {
        queued['GET /me/tokens'] = [problem(403, 'two_factor_required', { detail: 'Set up two-factor first.' })];
        const { client } = setup(OFF);
        await settled(client);
        expect(client.getQueryState(queryKeys.apiTokens)?.status).toBe('error');
        expect(sectionNow()).not.toBeInTheDocument();
        expect(screen.queryByText('Set up two-factor first.')).not.toBeInTheDocument();
    });

    it('asks for nothing while two-factor must be set up first', async () => {
        tokens = [row()];
        setup({ ...OFF, second_factor: false });
        expect(await screen.findByRole('region', { name: 'Passkeys' })).toBeInTheDocument();
        expect(sectionNow()).not.toBeInTheDocument();
        expect(requests('GET /me/tokens')).toHaveLength(0);
    });

    it('closes the create dialog when the setting changes under it, and does not open it again', async () => {
        const { user, client } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await screen.findByText(PLAIN);
        act(() => { client.setQueryData(queryKeys.me, OFF); });
        await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
        expect(within(await section()).getByRole('button', { name: 'Revoke Laptop' })).toBeInTheDocument();
        expect(document.documentElement.outerHTML).not.toContain(PLAIN);
        act(() => { client.setQueryData(queryKeys.me, ME); });
        expect(await screen.findByRole('button', { name: 'Create a token' })).toBeInTheDocument();
        expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    });
});

describe('creating an API token', () => {
    it('sends exactly the four fields, with 90 days as the default', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        expect(within(dialog).getByLabelText('Name')).toHaveFocus();
        await user.type(within(dialog).getByLabelText('Name'), '  Laptop ');
        expect(within(dialog).getByRole('combobox', { name: 'Valid for' })).toHaveValue('90');
        await submit(user, dialog);
        expect(await screen.findByText(PLAIN)).toBeInTheDocument();
        expect(sentBodies()).toEqual([{ name: 'Laptop', abilities: ['read'], domains: 'all', days: 90 }]);
    });

    it('sends the chosen permissions, domains and lifetime', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Agent');
        await user.click(within(dialog).getByRole('radio', { name: 'Only the domains I choose' }));
        await user.click(await within(dialog).findByRole('checkbox', { name: 'häydä.fi' }));
        await user.click(box(dialog, 'Forwarding'));
        await user.click(box(dialog, 'Sensitive forwarding'));
        await user.click(box(dialog, 'Mailboxes'));
        await user.selectOptions(within(dialog).getByRole('combobox', { name: 'Valid for' }), '365');
        await submit(user, dialog);
        await screen.findByText(PLAIN);
        expect(sentBodies()).toEqual([
            { name: 'Agent', abilities: ['read', 'mailboxes', 'forwarding', 'forwarding:sensitive'], domains: ['xn--hydd-loa.fi'], days: 365 },
        ]);
    });

    it('always includes reading', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        const read = box(dialog, 'Read');
        expect(read).toBeChecked();
        expect(read).toBeDisabled();
        expect(describedBy(read)).toContain('Always included.');
    });

    it('drops the permissions that need all domains when domains are chosen, and says why', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Agent');
        for (const name of ['Domains', 'Blocked addresses']) {
            await user.click(box(dialog, name));
            expect(box(dialog, name)).toBeChecked();
            expect(describedBy(box(dialog, name))).not.toContain('Only for a token that reaches all domains.');
        }
        await user.click(within(dialog).getByRole('radio', { name: 'Only the domains I choose' }));
        for (const name of ['Domains', 'Blocked addresses']) {
            expect(box(dialog, name)).toBeDisabled();
            expect(box(dialog, name)).not.toBeChecked();
            expect(describedBy(box(dialog, name))).toContain('Only for a token that reaches all domains.');
        }
        await user.click(await within(dialog).findByRole('checkbox', { name: 'example.org' }));
        // Back to all domains: the domain picked meanwhile and the dropped permissions are not sent.
        await user.click(within(dialog).getByRole('radio', { name: 'All domains' }));
        expect(box(dialog, 'Domains')).toBeEnabled();
        await submit(user, dialog);
        await screen.findByText(PLAIN);
        expect(sentBodies()).toEqual([{ name: 'Agent', abilities: ['read'], domains: 'all', days: 90 }]);
    });

    it('ties sensitive forwarding to forwarding and explains the danger', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Agent');
        const sensitive = box(dialog, 'Sensitive forwarding');
        expect(sensitive).toBeDisabled();
        expect(describedBy(sensitive)).toContain('Choose “Forwarding” first.');
        expect(describedBy(sensitive)).toContain(
            "Lets the token send mail to outside addresses and forward an existing mailbox's mail. Anyone who gets hold of the token could have mail sent to themselves.",
        );
        await user.click(box(dialog, 'Forwarding'));
        expect(sensitive).toBeEnabled();
        expect(describedBy(sensitive)).not.toContain('Choose “Forwarding” first.');
        await user.click(sensitive);
        await user.click(box(dialog, 'Forwarding'));
        expect(sensitive).not.toBeChecked();
        expect(sensitive).toBeDisabled();
        await submit(user, dialog);
        await screen.findByText(PLAIN);
        expect(sentBodies()).toEqual([{ name: 'Agent', abilities: ['read'], domains: 'all', days: 90 }]);
    });

    it('asks for a name and for at least one domain before sending', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.click(within(dialog).getByRole('radio', { name: 'Only the domains I choose' }));
        await within(dialog).findByRole('checkbox', { name: 'example.org' });
        await submit(user, dialog);
        expect(describedBy(within(dialog).getByLabelText('Name'))).toContain('Enter a name for the token.');
        expect(describedBy(within(dialog).getByRole('group', { name: 'Domains' }))).toContain('Choose at least one domain.');
        expect(within(dialog).getByLabelText('Name')).toHaveFocus();
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        expect(within(dialog).getByRole('group', { name: 'Domains' })).toHaveFocus();
        expect(requests('POST /me/tokens')).toHaveLength(0);
    });

    it('filters many domains, keeps the chosen ones in sight and stops at 200', async () => {
        names = Array.from({ length: 201 }, (_, i) => ({ name: `d${i}.example`, unicode_name: `d${i}.example`, mailbox_count: 0, role: 'admin' }));
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.click(within(dialog).getByRole('radio', { name: 'Only the domains I choose' }));
        await user.click(await within(dialog).findByRole('checkbox', { name: 'd3.example' }));
        await user.type(within(dialog).getByLabelText('Find a domain'), 'D200');
        expect(box(dialog, 'd3.example')).toBeChecked();
        expect(box(dialog, 'd200.example')).toBeEnabled();
        expect(within(dialog).queryByRole('checkbox', { name: 'd4.example' })).not.toBeInTheDocument();
        await user.clear(within(dialog).getByLabelText('Find a domain'));
        const all = within(within(dialog).getByRole('group', { name: 'Domains' })).getAllByRole('checkbox');
        expect(all).toHaveLength(201);
        act(() => all.forEach((el, i) => {
            if (i !== 3 && i !== 200) el.click();
        }));
        await waitFor(() => expect(box(dialog, 'd200.example')).toBeDisabled());
        expect(dialog).toHaveTextContent('200 domains chosen');
        expect(describedBy(box(dialog, 'd200.example'))).toBe('You can choose at most 200 domains.');
        expect(box(dialog, 'd3.example')).toBeEnabled();
    // Every one of the 199 clicks renders 201 rows: over 5 seconds on a slow CI runner.
    }, 20_000);

    it('says when there are no domains to choose, and lets a failed list be retried', async () => {
        names = [];
        queued['GET /domains/names'] = [problem(500, 'server_error', { detail: 'Broken.' })];
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.click(within(dialog).getByRole('radio', { name: 'Only the domains I choose' }));
        expect(await within(dialog).findByText('Broken.')).toBeInTheDocument();
        await user.click(within(dialog).getByRole('button', { name: 'Retry' }));
        expect(await within(dialog).findByText('There are no domains to choose.')).toBeInTheDocument();
    });

    it('confirms with step-up on a 423 and then retries', async () => {
        queued['POST /me/tokens'] = [problem(423, 'step_up_required')];
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        const step = await screen.findByRole('dialog', { name: "Confirm it's you" });
        await user.type(within(step).getByLabelText('Password'), 'summersun-long');
        await user.click(within(step).getByRole('button', { name: 'Confirm' }));
        expect(await screen.findByText(PLAIN)).toBeInTheDocument();
        const body = { name: 'Laptop', abilities: ['read'], domains: 'all', days: 90 };
        expect(sentBodies()).toEqual([body, body]);
    });

    it('keeps the form as it was, without an error, when step-up is cancelled', async () => {
        queued['POST /me/tokens'] = [problem(423, 'step_up_required')];
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        const step = await screen.findByRole('dialog', { name: "Confirm it's you" });
        await user.click(within(step).getByRole('button', { name: 'Cancel' }));
        await waitFor(() => expect(within(dialog).getByRole('button', { name: 'Create token' })).toBeEnabled());
        expect(within(dialog).getByLabelText('Name')).toHaveValue('Laptop');
        expect(screen.queryByRole('alert')).not.toBeInTheDocument();
        expect(requests('POST /me/tokens')).toHaveLength(1);
    });

    it('does not close while the token is being made', async () => {
        let answer: (r: Response) => void = () => {};
        queued['POST /me/tokens'] = [new Promise<Response>((resolve) => { answer = resolve; })];
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await user.keyboard('{Escape}');
        await user.click(screen.getByTestId('overlay-backdrop'));
        expect(within(dialog).getByRole('button', { name: 'Cancel' })).toBeDisabled();
        // What was sent is fixed, so nothing in the form may be changed any more.
        expect(within(dialog).getByLabelText('Name')).toBeDisabled();
        expect(within(dialog).getByRole('radio', { name: 'All domains' })).toBeDisabled();
        expect(box(dialog, 'Mailboxes')).toBeDisabled();
        expect(within(dialog).getByRole('combobox', { name: 'Valid for' })).toBeDisabled();
        answer(reply({ token: PLAIN, api_token: row() }, 201));
        expect(await screen.findByText(PLAIN)).toBeInTheDocument();
    });

    it('shows the token once: copied, closed only with Done, and gone from page and caches', async () => {
        const { user, client } = setup();
        const writeText = vi.spyOn(navigator.clipboard, 'writeText');
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);

        const shown = await screen.findByRole('dialog', { name: 'API token created' });
        expect(within(shown).getByText(PLAIN)).toHaveClass('font-mono');
        expect(within(shown).getByRole('heading', { name: 'Copy the token now' })).toHaveFocus();
        expect(shown).toHaveTextContent('It is shown only once.');
        await user.click(within(shown).getByRole('button', { name: 'Copy' }));
        expect(writeText).toHaveBeenCalledWith(PLAIN);
        expect(await within(shown).findByRole('button', { name: 'Copied' })).toBeInTheDocument();

        await user.keyboard('{Escape}');
        await user.click(screen.getByTestId('overlay-backdrop'));
        expect(screen.getByText(PLAIN)).toBeInTheDocument();
        expect(cacheText(client)).not.toContain(PLAIN);
        for (const status of screen.queryAllByRole('status')) expect(status).not.toHaveTextContent(PLAIN);

        await user.click(within(shown).getByRole('button', { name: 'Done' }));
        expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
        expect(await section()).toHaveFocus();
        expect(await within(await section()).findByText('Laptop')).toBeInTheDocument();
        expect(document.documentElement.outerHTML).not.toContain(PLAIN);
        expect(cacheText(client)).not.toContain(PLAIN);
        expect(JSON.stringify([{ ...sessionStorage }, { ...localStorage }, location.href])).not.toContain(PLAIN);

        const again = await openCreate(user);
        expect(within(again).getByLabelText('Name')).toHaveValue('');
    });

    it('forgets the token on pagehide', async () => {
        const { user, client } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await screen.findByText(PLAIN);
        window.dispatchEvent(new Event('pagehide'));
        expect(document.documentElement.outerHTML).not.toContain(PLAIN);
        expect(cacheText(client)).not.toContain(PLAIN);
    });

    it('forgets the token when it is unmounted', async () => {
        const { user, client } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await screen.findByText(PLAIN);
        await dropSection(client);
        expect(document.documentElement.outerHTML).not.toContain(PLAIN);
        expect(cacheText(client)).not.toContain(PLAIN);
        client.setQueryData(queryKeys.me, ME);
        expect(await createButton()).toBeInTheDocument();
        expect(document.documentElement.outerHTML).not.toContain(PLAIN);
    });

    it('aborts the request when unmounted while it is out', async () => {
        let answer: (r: Response) => void = () => {};
        queued['POST /me/tokens'] = [new Promise<Response>((resolve) => { answer = resolve; })];
        const { user, client } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await waitFor(() => expect(requests('POST /me/tokens')).toHaveLength(1));
        const { signal } = requests('POST /me/tokens')[0]![1] as RequestInit;
        expect(signal?.aborted).toBe(false);
        await dropSection(client);
        expect(signal?.aborted).toBe(true);
        await act(async () => { answer(reply({ token: PLAIN, api_token: row() }, 201)); await Promise.resolve(); });
        expect(document.documentElement.outerHTML).not.toContain(PLAIN);
        expect(cacheText(client)).not.toContain(PLAIN);
    });

    it('closes step-up and does not retry when unmounted while it asks', async () => {
        queued['POST /me/tokens'] = [problem(423, 'step_up_required')];
        const { user, client } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await screen.findByRole('dialog', { name: "Confirm it's you" });
        await dropSection(client);
        await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
        expect(requests('POST /me/tokens')).toHaveLength(1);
    });

    it('sends one request for a double submit', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        const form = dialog.querySelector('form')!;
        // Both before React can draw the form as busy.
        act(() => {
            fireEvent.submit(form);
            fireEvent.submit(form);
        });
        await screen.findByText(PLAIN);
        expect(requests('POST /me/tokens')).toHaveLength(1);
    });

    it.each([
        ['en', 'a lost connection', () => new TypeError('Failed to fetch')],
        ['en', 'a 500', () => problem(500, 'server_error', { detail: 'Broken.' })],
        ['fi', 'a 500', () => problem(500, 'server_error', { detail: 'Broken.' })],
    ] as const)('says in %s after %s that the token may exist, and lists it', async (locale, _what, failure) => {
        await setLocale(locale);
        const fi = locale === 'fi';
        const { user } = setup({ ...ME, locale });
        const open = await screen.findByRole('button', { name: fi ? 'Luo API-tunnus' : 'Create a token' });
        await waitFor(() => expect(open).toBeEnabled());
        await user.click(open);
        const dialog = screen.getByRole('dialog');
        await user.type(within(dialog).getByLabelText(fi ? 'Nimi' : 'Name'), 'Laptop');
        queued['POST /me/tokens'] = [failure()];
        tokens = [row()];
        await user.click(within(dialog).getByRole('button', { name: fi ? 'Luo tunnus' : 'Create token' }));
        const alert = await within(dialog).findByRole('alert');
        expect(alert).toHaveTextContent(fi
            ? 'Palvelimelta ei saatu selvää vastausta, joten API-tunnus on voitu luoda. Sulje tämä ikkuna ja tarkista luettelo: jos tunnus on siellä, poista se käytöstä, koska sitä ei voi enää näyttää.'
            : "The server gave no clear answer, so the token may have been created. Close this dialog and check the list: if the token is there, revoke it, because it can't be shown again.");
        expect(alert).toHaveFocus();
        expect(await screen.findByText('Laptop')).toBeInTheDocument();
    });

    it('looks again on closing, for a token the server finished late', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        const before = requests('GET /me/tokens').length;
        queued['POST /me/tokens'] = [new TypeError('Failed to fetch')];
        await submit(user, dialog);
        await within(dialog).findByRole('alert');
        await waitFor(() => expect(requests('GET /me/tokens')).toHaveLength(before + 1));
        tokens = [row()];
        await user.click(within(dialog).getByRole('button', { name: 'Cancel' }));
        expect(await screen.findByRole('button', { name: 'Revoke Laptop' })).toBeInTheDocument();
    });

    it('describes the domain choices without making the hint part of their name', async () => {
        const { user } = setup();
        const dialog = await openCreate(user);
        expect(describedBy(within(dialog).getByRole('radio', { name: 'All domains' }))).toBe('Every domain you can use, also those you get later.');
        expect(describedBy(within(dialog).getByRole('radio', { name: 'Only the domains I choose' }))).toBe("You can't add domains to the token later.");
    });

    it.each([
        ['abilities.1', (d: HTMLElement) => within(d).getByRole('group', { name: 'Permissions' })],
        ['days', (d: HTMLElement) => within(d).getByRole('combobox', { name: 'Valid for' })],
    ] as const)('moves the focus to the field a server error is about (%s)', async (key, field) => {
        queued['POST /me/tokens'] = [problem(422, 'validation_failed', { errors: { [key]: ['Bad.'] } })];
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await within(dialog).findByText('Bad.');
        expect(field(dialog)).toHaveFocus();
    });

    it('says so when copying fails', async () => {
        const { user } = setup();
        vi.spyOn(navigator.clipboard, 'writeText').mockRejectedValue(new Error('no'));
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        await user.click(await screen.findByRole('button', { name: 'Copy' }));
        expect(await screen.findByText("Couldn't copy. Select the text and copy it yourself.")).toBeInTheDocument();
        expect(screen.getByRole('button', { name: 'Copy' })).toBeInTheDocument();
    });

    it("shows the server's errors at their fields", async () => {
        queued['POST /me/tokens'] = [problem(422, 'validation_failed', {
            errors: { name: ['Bad name.'], 'abilities.1': ['Bad permission.'], domains: ['Bad domain.'], days: ['Bad days.'] },
        })];
        const { user } = setup();
        const dialog = await openCreate(user);
        await user.type(within(dialog).getByLabelText('Name'), 'Laptop');
        await submit(user, dialog);
        expect(await within(dialog).findAllByRole('alert')).toHaveLength(4);
        expect(within(dialog).getByLabelText('Name')).toHaveFocus();
        expect(describedBy(within(dialog).getByLabelText('Name'))).toContain('Bad name.');
        expect(describedBy(within(dialog).getByRole('group', { name: 'Permissions' }))).toContain('Bad permission.');
        expect(describedBy(within(dialog).getByRole('group', { name: 'Domains' }))).toContain('Bad domain.');
        expect(describedBy(within(dialog).getByRole('combobox', { name: 'Valid for' }))).toContain('Bad days.');
    });

    it.each([
        ['en', 403, 'api_tokens_disabled', 'API tokens are not available for your account.'],
        ['en', 409, 'token_limit', 'You can have at most 10 API tokens. Revoke one before creating another.'],
        ['fi', 403, 'api_tokens_disabled', 'API-tunnukset eivät ole käytössä tililläsi.'],
        ['fi', 409, 'token_limit', 'Sinulla voi olla enintään 10 API-tunnusta. Poista yksi käytöstä ennen uuden luomista.'],
    ] as const)('explains in %s a %i %s', async (locale, status, code, text) => {
        await setLocale(locale);
        queued['POST /me/tokens'] = [problem(status, code, { detail: 'Server words.' })];
        const { user } = setup({ ...ME, locale });
        const open = await screen.findByRole('button', { name: locale === 'fi' ? 'Luo API-tunnus' : 'Create a token' });
        await waitFor(() => expect(open).toBeEnabled());
        await user.click(open);
        const dialog = screen.getByRole('dialog');
        await user.type(within(dialog).getByLabelText(locale === 'fi' ? 'Nimi' : 'Name'), 'Laptop');
        const before = requests('GET /me/tokens').length;
        await user.click(within(dialog).getByRole('button', { name: locale === 'fi' ? 'Luo tunnus' : 'Create token' }));
        expect(await within(dialog).findByRole('alert')).toHaveTextContent(text);
        // At the limit the list on the page was out of date.
        if (code === 'token_limit') await waitFor(() => expect(requests('GET /me/tokens').length).toBeGreaterThan(before));
    });

    it('shows the approved warning in Finnish', async () => {
        await setLocale('fi');
        const { user } = setup({ ...ME, locale: 'fi' });
        const open = await screen.findByRole('button', { name: 'Luo API-tunnus' });
        await waitFor(() => expect(open).toBeEnabled());
        await user.click(open);
        expect(screen.getByRole('dialog')).toHaveTextContent(
            'Tunnuksella voi ohjata postia ulkopuolisiin osoitteisiin ja edelleenlähettää olemassa olevan postilaatikon viestejä. Jos tunnus päätyy vääriin käsiin, sillä voi ohjata viestejä itselleen.',
        );
    });
});

describe('revoking API tokens', () => {
    it('asks first, then removes the row and keeps the focus in the section', async () => {
        tokens = [row(), row({ id: 9, name: 'Server' })];
        const { user } = setup();
        await user.click(await screen.findByRole('button', { name: 'Revoke Laptop' }));
        const dialog = screen.getByRole('dialog', { name: 'Revoke this API token?' });
        expect(dialog).toHaveTextContent('Laptop');
        expect(requests('DELETE /me/tokens/7')).toHaveLength(0);
        await user.click(within(dialog).getByRole('button', { name: 'Revoke token' }));
        await waitFor(() => expect(screen.queryByRole('button', { name: 'Revoke Laptop' })).not.toBeInTheDocument());
        expect(screen.getByRole('button', { name: 'Revoke Server' })).toBeInTheDocument();
        expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
        expect(screen.getByText('API token revoked.')).toBeInTheDocument();
        expect(await section()).toHaveFocus();
    });

    it('revokes nothing when cancelled', async () => {
        tokens = [row()];
        const { user } = setup();
        const button = await screen.findByRole('button', { name: 'Revoke Laptop' });
        await user.click(button);
        await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Cancel' }));
        expect(requests('DELETE /me/tokens/7')).toHaveLength(0);
        expect(button).toHaveFocus();
    });

    it('drops a token that was already gone (404)', async () => {
        tokens = [row()];
        const { user } = setup();
        await user.click(await screen.findByRole('button', { name: 'Revoke Laptop' }));
        tokens = [];
        queued['DELETE /me/tokens/7'] = [problem(404, 'not_found')];
        await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Revoke token' }));
        expect(await screen.findByText('You have no API tokens.')).toBeInTheDocument();
        expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    });

    it('keeps the dialog with the error when it fails', async () => {
        tokens = [row()];
        queued['DELETE /me/tokens/7'] = [problem(500, 'server_error', { detail: 'Broken.' })];
        const { user } = setup();
        await user.click(await screen.findByRole('button', { name: 'Revoke Laptop' }));
        const dialog = screen.getByRole('dialog');
        await user.click(within(dialog).getByRole('button', { name: 'Revoke token' }));
        expect(await within(dialog).findByRole('alert')).toHaveTextContent('Broken.');
        expect(screen.getByRole('button', { name: 'Revoke Laptop' })).toBeInTheDocument();
    });

    it('drops the tokens that a password change revoked', async () => {
        tokens = [row()];
        const { user } = setup();
        await screen.findByText('Laptop');
        tokens = [];
        await user.type(screen.getByLabelText('Current password'), 'old-password-123');
        await user.type(screen.getByLabelText('New password'), 'Correct-Horse-Battery-9');
        await user.type(screen.getByLabelText('Confirm new password'), 'Correct-Horse-Battery-9');
        await user.click(screen.getByRole('button', { name: 'Change password' }));
        expect(await screen.findByText('You have no API tokens.')).toBeInTheDocument();
    });

    it('drops the tokens that signing out everywhere revoked', async () => {
        tokens = [row()];
        const { user } = setup();
        await screen.findByText('Laptop');
        tokens = [];
        await user.click(screen.getByRole('button', { name: 'Sign out everywhere' }));
        await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Sign out everywhere' }));
        expect(await screen.findByText('You have no API tokens.')).toBeInTheDocument();
    });
});
