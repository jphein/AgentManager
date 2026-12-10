# AgentManager — outside backends

Tiered backlog of every outside source or service this project talks to (rule: every project with outside sources keeps this file).
Status: live · planned · idea. Account/plan: what it needs. Caveats: rights/terms. Token: the credential the call needs (name the vault item or the kind, never a value). Token-less by: a route that needs no credential, or "unclear".

| tier | backend | what for | account / plan | caveats | status | Token | Token-less by |
|---|---|---|---|---|---|---|---|
| real API | OpenRouter (Anthropic-compatible endpoint used by the Claude CLI in agent containers) | model calls from agent processes | unclear | unclear | live | `ANTHROPIC_AUTH_TOKEN` (sk-or- key) | unclear |
| real API | Anthropic API, direct (sk-ant- key, selectable in settings) | model calls when direct mode is chosen | unclear | unclear | live | `ANTHROPIC_API_KEY` | unclear |
| real API | Linear (MCP server, OAuth flow, issue workflow links) | issue links and Linear MCP tools | unclear | unclear | live | `LINEAR_API_KEY`, or `LINEAR_OAUTH_CLIENT_ID` / `LINEAR_OAUTH_CLIENT_SECRET` | unclear |
| vendor | Google Cloud: Cloud Run, GCS, Secret Manager, Cloud Monitoring | hosting and deploy | unclear | unclear | live | unclear | unclear |
| vendor | Figma MCP server (template) | design file access for agents | unclear | unclear | planned | `FIGMA_TOKEN` | unclear |
| support | Slack MCP (template) | agent messaging tools | unclear | unclear | planned | unclear | unclear |
| support | Google Calendar MCP (template) | calendar tools for agents | unclear | unclear | planned | unclear | unclear |

## Where this came from

- OpenRouter: `.env.example:2-5`, `src/routes/config.ts:25`
- Anthropic API direct: `src/routes/config.ts:69-79`
- Linear: `.env.example:22`, `src/mcp-oauth-manager.ts:72-78`, `src/routes/linear-workflows.ts:45`, `mcp/settings-template.json:33-34`
- Google Cloud: `CLAUDE.md:13`, `.github/workflows/deploy.yml:79`
- Figma MCP: `mcp/settings-template.json:23-26`
- Slack MCP: `mcp/settings-template.json:20`
- Google Calendar MCP: `mcp/settings-template.json:15`

Skeleton written 2026-12-10 from the repo's own files only; unclear cells are for the owner.
