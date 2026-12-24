# EmailSquire for AI agents

With this skill, Claude Code and Codex can look things up in EmailSquire and do routine mail administration for you: "Which addresses forward to anna@example.org?" or "Create the alias sales@example.org for Anna and Ben". They use the API tokens of the console, and a token can never do more than you can yourself.

The folder `emailsquire/` has everything:

- `SKILL.md`: the instructions that the agent reads
- `scripts/emailsquire`: a small command-line client, in Bash. It needs `curl` and `jq`, and you can use it without an agent too.
- `reference/openapi.json`: the API that a token reaches

It is for your own computer. The release that runs on the mail server does not contain it.

## Install

1. Put the skill where Codex looks for it, and link it for Claude Code. In a checkout of this repository:

   ```sh
   mkdir -p ~/.agents/skills ~/.claude/skills
   cp -R clients/agent/emailsquire ~/.agents/skills/emailsquire
   ln -s ~/.agents/skills/emailsquire ~/.claude/skills/emailsquire
   ```

   If you want the skill to follow the checkout, link it instead of copying: `ln -s "$PWD/clients/agent/emailsquire" ~/.agents/skills/emailsquire`. To update a copy, delete `~/.agents/skills/emailsquire` and copy it again.

2. Put the client on your `PATH`. The permission rules below match the command `emailsquire`, not its full path. With `~/.local/bin` on your `PATH`:

   ```sh
   mkdir -p ~/.local/bin
   ln -s ~/.agents/skills/emailsquire/scripts/emailsquire ~/.local/bin/emailsquire
   ```

3. Create a token in the console: My profile → API tokens → "Create a token". Give it only the permissions and domains it needs. "Sensitive forwarding" lets it send people's mail outside your domains, so leave that out unless you need it. If there is no such section, the server's administrator has not allowed API tokens for your account, or you have to set up two-factor authentication first.

4. Save the token on this computer. Do this yourself, in a terminal, and never paste a token into a chat:

   ```sh
   emailsquire login
   emailsquire self
   ```

   `login` asks for the console's address and the token, and checks them. It stores both in `~/.config/emailsquire/credentials`, which only your account can read. `self` shows what the token may do and when it expires.

## Permissions in Claude Code

Add these rules to `~/.claude/settings.json`, beside what is there. Reading then needs no approval, and every change asks you:

```json
{
  "permissions": {
    "allow": ["Bash(emailsquire self)", "Bash(emailsquire get *)"],
    "ask": ["Bash(emailsquire write *)"]
  }
}
```

The `ask` rule matters: Claude Code can start in auto mode, in which it runs commands without asking you, but no mode approves a command that matches an `ask` rule by itself. In a command such as `emailsquire get … && other-command`, each part needs its own permission. The rules only match the command as it is written here. They don't match the client by its full path or inside `sh -c '…'`: your permission mode decides about those. See [Configure permissions](https://code.claude.com/docs/en/permissions).

If you have turned on Claude Code's sandbox, it can also ask before the client connects to your server.

## Permissions in Codex

By default, Codex runs commands in a sandbox without network access, and the client fails there: with `connection_failed`, or with an error from `mktemp` if the sandbox is read-only. A rule can let a command run outside the sandbox. Create `~/.codex/rules/emailsquire.rules` and restart Codex:

```python
prefix_rule(
    pattern = ["emailsquire", ["get", "self"]],
    decision = "allow",
    justification = "Reads from EmailSquire",
    match = ["emailsquire self", "emailsquire get domains/names"],
    not_match = ["emailsquire write POST domains", "emailsquire login"],
)
prefix_rule(
    pattern = ["emailsquire", "write"],
    decision = "prompt",
    justification = "Changes mail settings",
)
```

- `allow` runs `get` and `self` outside the sandbox without asking. `prompt` asks before each `write`.
- Without the rules, Codex asks for approval when a command needs the network. Approve `emailsquire get` and `emailsquire self` if you like, but don't accept a saved rule for `emailsquire` alone: it would cover `write` as well.
- Codex checks each part of a simple chain such as `emailsquire get … && other-command` on its own. It doesn't take a command with redirection, variables or wildcards apart, so the rules don't match that.
- With automatic approval review (`approvals_reviewer = "auto_review"`, "Approve for me" in the desktop app), another AI may answer the prompts instead of you. Set `approvals_reviewer = "user"` in `~/.codex/config.toml` to answer them yourself.
- With OpenAI's cybersecurity models, the Codex CLI ignores `allow` rules, so you are asked for reads too.
- You don't need `network_access = true` for this. It would open the network to every command.

Rules are experimental in Codex and may change. See [Rules](https://developers.openai.com/codex/rules) and [Agent approvals and security](https://developers.openai.com/codex/agent-approvals-security). To test the file:

```sh
codex execpolicy check --pretty --rules ~/.codex/rules/emailsquire.rules -- emailsquire get domains/names
```

## Use it

Ask in your own words. Codex may see only the skill's name before it opens it, so mention EmailSquire or write `$emailsquire` in your request. In Claude Code, `/emailsquire` does the same.

Some things no token can do, such as deleting a mailbox, setting a password or changing who has access. The agent then tells you where to do it in the console.

## What protects your mail server

**The prompts are not a security boundary.** An agent that can run commands as you can also read the credentials file and call the API with `curl`. The prompt before `emailsquire write` catches mistakes, not an agent that has been tricked, for example by text in a web page. What limits the damage is the token itself: its permissions, its domains and its expiry date, which the server enforces. So:

- make a token with few permissions, only for the domains you need, and for 30 days if that is enough
- look at the Activity page in the console: it names the token beside every change made with it

## Stop it

- Revoke the token on My profile. It stops working at once, wherever it is stored. Do this first if you think that somebody else has it.
- `emailsquire logout` deletes the token from this computer, but the token itself works until you revoke it or it expires.
- Changing or resetting your password and "Sign out everywhere" revoke all your tokens. So does a two-factor reset, and gaining or losing the server-admin role; a new role on a domain does not. Create a new one and run `emailsquire login` again.
