import { expect, type Page, test } from '@playwright/test';
import { confirmStepUp, seed, signIn } from './support';

/**
 * API tokens from creation to revocation: the admin creates a token in My profile and reads it from the
 * shown-once dialog, a script that has only the token (a request context without the browser's cookies)
 * creates a mailbox, the activity log names the token beside the admin, and after the admin revokes it
 * the token is refused. The token is never printed or put in a title.
 */

const NAME = 'Deploy script on the build server for example.org';
const LOCAL = 'e2e-token';
const ADDRESS = `${LOCAL}@example.org`;

test.beforeAll(() => seed());

/** The visible element with `text` (the table on a wide screen, the cards on a phone). */
function shown(page: Page, text: string) {
    return page.getByRole('main').getByText(text).filter({ visible: true }).first();
}

test('a token made in My profile creates a mailbox, shows in the activity log, and stops working when revoked', async ({ page, playwright, baseURL }) => {
    await signIn(page);
    await page.goto('/profile');
    await expect(page.getByRole('heading', { name: 'API tokens', exact: true })).toBeVisible();
    await expect(page.getByText('You have no API tokens.')).toBeVisible();

    await page.getByRole('button', { name: 'Create a token', exact: true }).click();
    const dialog = page.getByRole('dialog', { name: 'Create an API token' });
    await dialog.getByLabel('Name', { exact: true }).fill(NAME);
    await dialog.getByRole('checkbox', { name: 'Mailboxes', exact: true }).check();
    await dialog.getByRole('button', { name: 'Create token', exact: true }).click();
    await confirmStepUp(page);

    const created = page.getByRole('dialog', { name: 'API token created' });
    await expect(created.getByRole('heading', { name: 'Copy the token now' })).toBeVisible();
    const token = (await created.locator('code').innerText()).trim();
    expect(token.length).toBeGreaterThan(20);
    await created.getByRole('button', { name: 'Done', exact: true }).click();
    await expect(created).toHaveCount(0);
    await expect(page.getByText(NAME, { exact: true })).toBeVisible();

    // A script has only the token: this context holds no cookie of the browser's session.
    const script = await playwright.request.newContext({ baseURL });
    try {
        const made = await script.post('/api/v1/token/domains/example.org/mailboxes', {
            headers: { 'X-EmailSquire-Token': token, Accept: 'application/json' },
            data: { local: LOCAL, quota_bytes: 1073741824 },
        });
        expect(made.status()).toBe(201);
        const body = (await made.json()) as { password_set: boolean };
        expect(body.password_set).toBe(false);

        // The log names the token beside the person, in the person's column and in the sentence.
        await page.goto('/activity');
        await expect(shown(page, `created mailbox ${ADDRESS}`)).toBeVisible();
        await expect(shown(page, `You (with token ${NAME})`)).toBeVisible();
        await page.goto('/');
        await expect(page.getByRole('listitem').filter({ hasText: `You (with token ${NAME}) created mailbox ${ADDRESS}` })).toBeVisible();

        // Revoking needs no step-up; the token is refused at once, with the one answer for every refusal.
        await page.goto('/profile');
        await page.getByRole('button', { name: `Revoke ${NAME}`, exact: true }).click();
        const confirm = page.getByRole('dialog', { name: 'Revoke this API token?' });
        await confirm.getByRole('button', { name: 'Revoke token', exact: true }).click();
        await expect(confirm).toHaveCount(0);
        await expect(page.getByText('You have no API tokens.')).toBeVisible();

        const refused = await script.get('/api/v1/token/domains/example.org/mailboxes', {
            headers: { 'X-EmailSquire-Token': token, Accept: 'application/json' },
        });
        expect(refused.status()).toBe(401);
        expect(((await refused.json()) as { code: string }).code).toBe('token_invalid');
    } finally {
        await script.dispose();
    }

    // The log keeps the token's name after the token is gone.
    await page.goto('/activity');
    await expect(shown(page, `You (with token ${NAME})`)).toBeVisible();
    await expect(shown(page, `revoked the API token ${NAME}`)).toBeVisible();
});
