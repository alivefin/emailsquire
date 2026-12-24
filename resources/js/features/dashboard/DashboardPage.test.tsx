import { beforeEach, describe, expect, it, vi } from 'vitest';
import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router';
import { apiFetch } from '../../api/client';
import { ApiProblem } from '../../api/problems';
import { queryKeys } from '../../api/types';
import { ToastProvider } from '../../components/ui/Toast';
import { expectModules, registerModule, resetModules } from '../../modules/registry';
import { testQueryClient } from '../../test/routing';
import { DashboardPage } from './DashboardPage';

vi.mock('../../api/client', () => ({ apiFetch: vi.fn() }));

const GIB = 1073741824;

function dashboard(over: Record<string, unknown> = {}) {
    return {
        counts: {
            domains: 100,
            domains_added_this_month: 2,
            mailboxes: 3214,
            forwarding: 4198,
            forwarding_local: 3120,
            forwarding_external: 1078,
        },
        near_full: {
            count: 1,
            items: [
                {
                    local: 'anna',
                    address: 'anna@example.org',
                    display_name: 'Anna Admin',
                    quota_bytes: 5 * GIB,
                    quota_is_default: true,
                    status: 'active',
                    used_bytes: 4.6 * GIB,
                    usage_checked_at: '2026-10-10T08:00:00Z',
                    forwarding_count: 0,
                    domain: 'example.org',
                },
            ],
        },
        recent_activity: [
            {
                id: 12,
                occurred_at: new Date(Date.now() - 5 * 60_000).toISOString(),
                actor_kind: 'user',
                actor_name: 'Markus',
                action: 'mailbox.delete',
                object_type: 'mailbox',
                object_key: 'old@example.org',
                domain_name: 'example.org',
                changes: null,
            },
        ],
        server_storage: {
            total_bytes: 100 * GIB,
            free_bytes: 58 * GIB,
            used_bytes: 42 * GIB,
            checked_at: '2026-10-10T08:00:00Z',
        },
        usage_checked_at: new Date(Date.now() - 12 * 60_000).toISOString(),
        ...over,
    };
}

const ADMIN = { id: 1, name: 'Anna Admin', email: 'anna@example.org', is_server_admin: true, managers_can_share: false, landing: null };
const MANAGER = { ...ADMIN, is_server_admin: false };
const NAMES = [{ name: 'example.org', unicode_name: 'example.org', mailbox_count: 1, role: 'admin' }];

/** `/me` and `/domains/names` from the arguments, `other` for anything it knows, the dashboard for the rest. */
function route(dash: unknown, { me = ADMIN, names = NAMES, other }: { me?: unknown; names?: unknown[]; other?: (path: string) => Promise<unknown> | undefined } = {}) {
    vi.mocked(apiFetch).mockImplementation(((path: string) => {
        if (path === '/me') return Promise.resolve(me);
        if (path === '/domains/names') return Promise.resolve({ data: names });
        const answer = other?.(path);
        if (answer) return answer;
        if (path.endsWith('/settings')) {
            return Promise.resolve({ max_mailboxes: null, max_quota_bytes_total: null, usage: { mailboxes: 0, quota_bytes_allocated: 0 } });
        }
        return Promise.resolve(dash);
    }) as typeof apiFetch);
}

function renderPage(client = testQueryClient()) {
    return render(
        <QueryClientProvider client={client}>
            <ToastProvider>
                <MemoryRouter>
                    <DashboardPage />
                </MemoryRouter>
            </ToastProvider>
        </QueryClientProvider>,
    );
}

beforeEach(() => {
    vi.mocked(apiFetch).mockReset();
    resetModules();
    route(dashboard());
});

function SummaryCard() {
    return <p>Example summary card</p>;
}

function CrashingCard(): never {
    throw new Error('card bug');
}

function withExampleModule(cards: string[]) {
    expectModules([{ name: 'example', route: '/example' }]);
    registerModule({
        name: 'example',
        routes: [{ path: '/example', element: null }],
        catalogues: { en: {}, fi: {} },
        dashboardCards: { summary: SummaryCard, broken: CrashingCard },
    });
    return { ...ADMIN, modules: [{ name: 'example', version: '1.0.0', route: '/example', nav: [], dashboard_cards: cards }] };
}

describe('DashboardPage', () => {
    it('renders the four stat cards', async () => {
        renderPage();
        expect(await screen.findByText('+2 this month')).toBeInTheDocument();
        expect(screen.getByText('Domains')).toBeInTheDocument();
        expect(screen.getByText('Mailboxes')).toBeInTheDocument();
        expect(screen.getByText('Forwarding')).toBeInTheDocument();
        expect(screen.getByText('Server storage')).toBeInTheDocument();
        expect(screen.getByText('100')).toBeInTheDocument();
        expect(screen.getByText('3 214')).toBeInTheDocument();
        expect(screen.getByText('4 198')).toBeInTheDocument();
        expect(screen.getByText('3 120 local · 1 078 external')).toBeInTheDocument();
        expect(screen.getByText('42 GB of 100 GB')).toBeInTheDocument();
    });

    it('says Not checked yet when server_storage is null', async () => {
        route(dashboard({ server_storage: null, usage_checked_at: null }));
        renderPage();
        expect(await screen.findByText('Not checked yet')).toBeInTheDocument();
        expect(screen.getByText('Usage not checked yet')).toBeInTheDocument();
    });

    it('shows when usage was last checked', async () => {
        renderPage();
        expect(await screen.findByText('Usage checked 12 min ago')).toBeInTheDocument();
    });

    it('lists near-full mailboxes and opens the edit drawer on click', async () => {
        route(dashboard(), {
            other: (path) => {
                if (path === '/domains/example.org/mailboxes/anna') return Promise.resolve(dashboard().near_full.items[0]);
                if (path.endsWith('/usage') || path.endsWith('/forwarding')) return new Promise(() => {});
                return undefined;
            },
        });
        renderPage();
        const row = await screen.findByRole('button', { name: /anna@example\.org/ });
        expect(within(row).getByRole('progressbar')).toBeInTheDocument();
        await userEvent.setup().click(row);
        const drawer = await screen.findByRole('dialog', { name: 'anna@example.org' });
        expect(await within(drawer).findByRole('button', { name: 'Save limit' })).toBeInTheDocument();
    });

    it('opens the new mailbox drawer with a domain select from Add mailbox', async () => {
        route(dashboard(), { names: [{ name: 'xn--bcher-kva.example', unicode_name: 'bücher.example', mailbox_count: 1, role: 'manager' }] });
        renderPage();
        const user = userEvent.setup();
        await user.click(await screen.findByRole('button', { name: 'Add mailbox' }));
        const drawer = screen.getByRole('dialog', { name: 'New mailbox' });
        expect(await within(drawer).findByRole('option', { name: 'bücher.example' })).toBeInTheDocument();
        expect(within(drawer).getByRole('combobox', { name: 'Domain' })).toHaveValue('xn--bcher-kva.example');
    });

    it('opens the forwarding drawer with a domain select from Add forwarding', async () => {
        route(dashboard(), {
            names: [
                { name: 'example.org', unicode_name: 'example.org', mailbox_count: 1, role: 'viewer' },
                { name: 'xn--bcher-kva.example', unicode_name: 'bücher.example', mailbox_count: 1, role: 'manager' },
            ],
            other: (path) => (path.endsWith('/mailboxes') ? Promise.resolve({ data: [], meta: { page: 1, per_page: 200, total: 0, last_page: 1 } }) : undefined),
        });
        renderPage();
        await userEvent.setup().click(await screen.findByRole('button', { name: 'Add forwarding' }));
        const drawer = screen.getByRole('dialog', { name: 'New forwarding address' });
        expect(await within(drawer).findByRole('option', { name: 'bücher.example' })).toBeInTheDocument();
        expect(within(drawer).getByRole('combobox', { name: 'Domain' })).toHaveValue('xn--bcher-kva.example');
    });

    it('shows recent activity as actor, sentence and time, with the activity-log link', async () => {
        renderPage();
        expect(await screen.findByText('Markus')).toBeInTheDocument();
        expect(screen.getByText('deleted mailbox old@example.org', { exact: false })).toBeInTheDocument();
        expect(screen.getByText('5 min ago')).toBeInTheDocument();
        expect(screen.getByRole('link', { name: 'Open activity log →' })).toHaveAttribute('href', '/activity');
    });

    it('names the API token beside the actor of a change it made', async () => {
        const [first] = dashboard().recent_activity;
        route(dashboard({ recent_activity: [{ ...first, via_token: 'Laptop with a very long name that has to wrap' }] }));
        renderPage();
        expect(await screen.findByText('Markus (with token Laptop with a very long name that has to wrap)')).toBeInTheDocument();
        expect(screen.getByText('deleted mailbox old@example.org', { exact: false })).toBeInTheDocument();
    });

    it('shows empty states', async () => {
        route(dashboard({ near_full: { count: 0, items: [] }, recent_activity: [] }));
        renderPage();
        expect(await screen.findByText('No mailboxes are close to their limit')).toBeInTheDocument();
        expect(screen.getByText('No activity yet')).toBeInTheDocument();
    });

    it('shows no server storage to someone who is not a server admin, but their domains\' activity', async () => {
        route(dashboard({ server_storage: null }), { me: MANAGER, names: [{ ...NAMES[0], role: 'manager' }] });
        const client = testQueryClient();
        renderPage(client);
        expect(await screen.findByText('Mailboxes close to their limit')).toBeInTheDocument();
        await waitFor(() => expect(client.getQueryData(queryKeys.me)).toEqual(MANAGER));
        await screen.findByRole('button', { name: 'Add mailbox' });
        expect(screen.queryByText('Server storage')).not.toBeInTheDocument();
        expect(screen.queryByText('Not checked yet')).not.toBeInTheDocument();
        expect(screen.getByRole('heading', { name: 'Recent activity' })).toBeInTheDocument();
        expect(screen.getByText('deleted mailbox old@example.org', { exact: false })).toBeInTheDocument();
        expect(screen.getByRole('link', { name: 'Open activity log →' })).toHaveAttribute('href', '/activity');
    });

    it('offers no Add mailbox or Add forwarding to someone who only views every domain', async () => {
        route(dashboard({ server_storage: null, recent_activity: [] }), { me: MANAGER, names: [{ ...NAMES[0], role: 'viewer' }] });
        const client = testQueryClient();
        renderPage(client);
        expect(await screen.findByText('Mailboxes close to their limit')).toBeInTheDocument();
        await waitFor(() => expect(client.getQueryData(queryKeys.domainNames)).toBeDefined());
        expect(screen.queryByRole('button', { name: 'Add mailbox' })).not.toBeInTheDocument();
        expect(screen.queryByRole('button', { name: 'Add forwarding' })).not.toBeInTheDocument();
    });

    it('shows an inline error with Retry', async () => {
        let failed = false;
        route(dashboard(), {
            other: (path) => {
                if (path !== '/dashboard' || failed) return undefined;
                failed = true;
                return Promise.reject(new ApiProblem({ status: 500, title: 'Server error' }));
            },
        });
        renderPage();
        expect(await screen.findByText('Server error')).toBeInTheDocument();
        await userEvent.setup().click(screen.getByRole('button', { name: 'Retry' }));
        expect(await screen.findByText('+2 this month')).toBeInTheDocument();
    });

    it('renders a module\'s registered dashboard card listed in /me', async () => {
        route(dashboard(), { me: withExampleModule(['summary']) });
        renderPage();
        expect(await screen.findByText('Example summary card')).toBeInTheDocument();
    });

    it('renders nothing for a card key the module did not register', async () => {
        const me = withExampleModule(['missing']);
        route(dashboard(), { me });
        const client = testQueryClient();
        renderPage(client);
        expect(await screen.findByText('+2 this month')).toBeInTheDocument();
        await waitFor(() => expect(client.getQueryData(queryKeys.me)).toEqual(me));
        expect(screen.queryByText('Example summary card')).not.toBeInTheDocument();
    });

    it('shows a card error in place of a crashing module card, and the rest of the dashboard', async () => {
        const consoleError = vi.spyOn(console, 'error').mockImplementation(() => {});
        route(dashboard(), { me: withExampleModule(['broken', 'summary']) });
        renderPage();
        expect(await screen.findByRole('heading', { name: "This card couldn't be shown" })).toBeInTheDocument();
        expect(screen.getByText('Something went wrong in this module. The rest of the dashboard works as usual.')).toBeInTheDocument();
        expect(screen.getByText('Example summary card')).toBeInTheDocument();
        expect(screen.getByText('+2 this month')).toBeInTheDocument();
        consoleError.mockRestore();
    });
});
