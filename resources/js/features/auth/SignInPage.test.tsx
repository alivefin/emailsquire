import { beforeEach, describe, expect, it, vi } from 'vitest';
import { act, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { apiFetch } from '../../api/client';
import { ApiProblem } from '../../api/problems';
import { queryKeys } from '../../api/types';
import { setLocale } from '../../i18n';
import { renderRoutes } from '../../test/routing';
import { SignInPage, safeNext } from './SignInPage';

vi.mock('../../api/client', () => ({
    apiFetch: vi.fn(),
    onSessionExpired: vi.fn(() => () => {}),
    onTwoFactorRequired: vi.fn(() => () => {}), onStepUpRequired: vi.fn(() => () => {}),
    ensureCsrf: vi.fn(),
}));

const ME = { id: 1, name: 'Anna Admin', email: 'anna@example.org', is_server_admin: true };
const unauthenticated = new ApiProblem({ status: 401, title: 'Unauthorized', code: 'unauthenticated' });
const wrongPassword = new ApiProblem({
    status: 422,
    title: 'Unprocessable Content',
    code: 'validation_failed',
    errors: { email: ['Email or password is wrong.'] },
});

const routes = [{ path: '/signin', element: <SignInPage /> }];

function mockApi(login: () => Promise<unknown>) {
    vi.mocked(apiFetch).mockImplementation((path: string) => {
        if (path === '/me') return Promise.reject(unauthenticated);
        if (path === '/auth/login') return login();
        return Promise.reject(new Error(`unexpected ${path}`));
    });
}

async function signIn(password = 'correct horse battery') {
    const user = userEvent.setup();
    await user.type(await screen.findByLabelText('Email'), 'anna@example.org');
    await user.type(screen.getByLabelText('Password'), password);
    return user;
}

beforeEach(() => {
    vi.mocked(apiFetch).mockReset();
});

describe('SignInPage', () => {
    it('shows the shield beside the product name, hidden from screen readers', async () => {
        mockApi(() => Promise.resolve(ME));
        renderRoutes(routes, '/signin');

        const mark = (await screen.findByText('EmailSquire')).querySelector('img');
        expect(mark).toHaveAttribute('src', '/favicon.svg');
        expect(mark).toHaveAttribute('alt', '');
    });

    it('shows the card with a subtitle for every role and the forgot-password link', async () => {
        mockApi(() => Promise.resolve(ME));
        renderRoutes(routes, '/signin');

        expect(await screen.findByRole('heading', { name: 'Sign in' })).toBeInTheDocument();
        expect(screen.getByText('Sign in to manage your email.')).toBeInTheDocument();
        expect(screen.queryByText(/server admins/i)).not.toBeInTheDocument();
        expect(screen.getByRole('link', { name: 'Forgot password?' })).toHaveAttribute('href', '/forgot-password');
        expect(screen.queryByText(/password changed/i)).not.toBeInTheDocument();
        expect(screen.queryByText(/session expired/i)).not.toBeInTheDocument();
        expect(screen.getByLabelText('Password')).toHaveAttribute('type', 'password');
    });

    it('shows the exact copy for a wrong password', async () => {
        mockApi(() => Promise.reject(wrongPassword));
        renderRoutes(routes, '/signin');

        const user = await signIn('wrong');
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByRole('alert')).toHaveTextContent('Email or password is wrong.');
        expect(screen.getByRole('heading', { name: 'Sign in' })).toBeInTheDocument();
    });

    it('drops the error when the language changes, since it was in the old language', async () => {
        mockApi(() => Promise.reject(wrongPassword));
        renderRoutes(routes, '/signin');
        const user = await signIn('wrong');
        await user.click(screen.getByRole('button', { name: 'Continue' }));
        expect(await screen.findByRole('alert')).toHaveTextContent('Email or password is wrong.');

        await act(() => setLocale('fi'));

        expect(screen.getByRole('heading', { name: 'Kirjaudu sisään' })).toBeInTheDocument();
        expect(screen.queryByRole('alert')).not.toBeInTheDocument();
        expect(screen.getByLabelText('Salasana')).not.toHaveAttribute('aria-invalid');
    });

    it('submits on Enter, sets the me query and returns to next with its query string', async () => {
        mockApi(() => Promise.resolve(ME));
        const { client } = renderRoutes(routes, '/signin?next=%2Fdomains%2Fexample.org%2Fmailboxes%3Fq%3Djo');

        const user = await signIn();
        await user.keyboard('{Enter}');

        expect(await screen.findByTestId('location')).toHaveTextContent('/domains/example.org/mailboxes?q=jo');
        expect(apiFetch).toHaveBeenCalledWith('/auth/login', {
            method: 'POST',
            json: { email: 'anna@example.org', password: 'correct horse battery' },
        });
        expect(client.getQueryData(queryKeys.me)).toEqual(ME);
    });

    it('keeps a console answer as me without its kind', async () => {
        mockApi(() => Promise.resolve({ kind: 'console', ...ME }));
        const { client } = renderRoutes(routes, '/signin');

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/$/);
        expect(client.getQueryData(queryKeys.me)).toEqual(ME);
    });

    it('sends a mailbox owner to /my and leaves the console signed out', async () => {
        mockApi(() => Promise.resolve({ kind: 'mailbox' }));
        const { client } = renderRoutes(routes, '/signin?next=%2Fdomains');

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/my$/);
        expect(client.getQueryData(queryKeys.me)).toBeNull();
    });

    it('signs in to the mailbox only when its owner asks, and keeps that choice after a refusal', async () => {
        let attempts = 0;
        mockApi(() => (++attempts === 1 ? Promise.reject(wrongPassword) : Promise.resolve({ kind: 'mailbox' })));
        const { client } = renderRoutes(routes, '/signin');

        const user = await signIn('wrong');
        const choice = screen.getByRole('checkbox', { name: 'I want to manage my mailbox' });
        expect(choice).not.toBeChecked();
        expect(screen.getByText('Tick this if your EmailSquire account has the same password as your mailbox.')).toBeInTheDocument();
        await user.click(choice);
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByRole('alert')).toHaveTextContent('Email or password is wrong.');
        expect(apiFetch).toHaveBeenLastCalledWith('/auth/login', {
            method: 'POST',
            json: { email: 'anna@example.org', password: 'wrong', mailbox: true },
        });
        expect(screen.getByRole('checkbox', { name: 'I want to manage my mailbox' })).toBeChecked();

        await user.clear(screen.getByLabelText('Password'));
        await user.type(screen.getByLabelText('Password'), 'correct horse battery');
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/my$/);
        expect(apiFetch).toHaveBeenLastCalledWith('/auth/login', {
            method: 'POST',
            json: { email: 'anna@example.org', password: 'correct horse battery', mailbox: true },
        });
        expect(client.getQueryData(queryKeys.me)).toBeNull();
    });

    it('falls back to / when next points off-site', async () => {
        mockApi(() => Promise.resolve(ME));
        renderRoutes(routes, '/signin?next=%2F%2Fevil.example');

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/$/);
    });

    it('shows the session expired banner for expired=1', async () => {
        mockApi(() => Promise.resolve(ME));
        renderRoutes(routes, '/signin?next=%2Fdomains&expired=1');

        expect(
            await screen.findByText('Your session has expired. Sign in again to continue.'),
        ).toBeInTheDocument();
    });

    it('lands a user with one domain on its mailboxes when there is no next', async () => {
        mockApi(() => Promise.resolve({ ...ME, is_server_admin: false, landing: 'xn--bcher-kva.example' }));
        renderRoutes(routes, '/signin');

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/domains\/xn--bcher-kva\.example\/mailboxes$/);
    });

    it('lands on the single domain when next is just / (the guard sends a bare visit there)', async () => {
        mockApi(() => Promise.resolve({ ...ME, is_server_admin: false, landing: 'example.org' }));
        renderRoutes(routes, '/signin?next=%2F');

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/domains\/example\.org\/mailboxes$/);
    });

    it('prefers next over the landing domain', async () => {
        mockApi(() => Promise.resolve({ ...ME, is_server_admin: false, landing: 'example.org' }));
        renderRoutes(routes, '/signin?next=%2Fprofile');

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/profile$/);
    });

    it("tells mailbox owners that their domain's manager resets a forgotten password", async () => {
        mockApi(() => Promise.resolve(ME));
        renderRoutes(routes, '/signin');

        expect(
            await screen.findByText("Mailbox owners: forgot your password? Ask your domain's manager."),
        ).toBeInTheDocument();
    });

    it('takes a mailbox owner to next when it is a portal page, and forgets any earlier portal answer', async () => {
        mockApi(() => Promise.resolve({ kind: 'mailbox' }));
        const { client } = renderRoutes(routes, '/signin?next=%2Fmy%2Fsettings');
        // An earlier probe found no portal session; the sign-in must not leave that behind.
        client.setQueryData(queryKeys.portalMe, null);

        const user = await signIn();
        await user.click(screen.getByRole('button', { name: 'Continue' }));

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/my\/settings$/);
        expect(client.getQueryData(queryKeys.portalMe)).toBeUndefined();
    });

    it('sends a visitor with a portal session to /my', async () => {
        vi.mocked(apiFetch).mockImplementation((path: string) => {
            if (path === '/me') return Promise.reject(unauthenticated);
            if (path === '/portal/me') return Promise.resolve({ address: 'anna@example.org' });
            return Promise.reject(new Error(`unexpected ${path}`));
        });
        renderRoutes(routes, '/signin?next=%2Fmy%2Fhelp');

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/my\/help$/);
    });

    it('sends a signed-in visitor to /', async () => {
        vi.mocked(apiFetch).mockResolvedValue(ME);
        renderRoutes(routes, '/signin');

        expect(await screen.findByTestId('location')).toHaveTextContent(/^\/$/);
    });
});

describe('safeNext', () => {
    it.each([
        [null, '/'],
        ['', '/'],
        ['domains', '/'],
        ['https://evil.example/', '/'],
        ['//evil.example', '/'],
        ['/\\evil.example', '/'],
        ['/\t/evil.example', '/'],
        ['/signin', '/'],
        ['/signin?next=%2F', '/'],
        ['/', '/'],
        ['/domains/example.org/mailboxes?q=jo', '/domains/example.org/mailboxes?q=jo'],
        ['/addresses?type=forward&page=2', '/addresses?type=forward&page=2'],
    ])('maps %j to %j', (raw, expected) => {
        expect(safeNext(raw)).toBe(expected);
    });
});
