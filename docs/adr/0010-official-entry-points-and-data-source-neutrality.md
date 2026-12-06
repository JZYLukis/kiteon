# ADR 0010: Official Entry Points & Data-Source Neutrality

- **Status**: Proposed (awaiting maintainer approval)
- **Date**: 2026-12-05
- **Deciders**: Maintainer
- **Related**:
  - [AGENTS.md](../../AGENTS.md) (Rule 1)
  - [docs/decisions.md](../decisions.md) (Decision 2 and Decision 16)
  - [docs/backend-capability-matrix.md](../backend-capability-matrix.md) (Section 7: Connector Entry-Point Registry)

---

## 1. Context

Rule 1 forbids reverse-engineering private vendor protocols, probing undocumented local services, injecting into host processes, and spoofing client identities. The public documents went one step further and said Kiteon connects only through "official public" entry points. That stronger sentence does not match two things the project already ships:

1. `zcode-acp` wraps `zcode app-server`. The vendor ships the command and lists it in the CLI's own help output, but no vendor document describes its wire protocol for third parties.
2. Kiteon Mobile queries vendor quota endpoints directly. Some are documented, some are called only by the vendor's own open-source release, and one is a key-based API with no public documentation.

The documents also called Kiteon "a neutral generic ACP client", which says neither what neutrality covers nor where the user's responsibility starts.

---

## 2. Decision

### 2.1 Entry points

Rule 1 is unchanged. An entry point that is official but undocumented for third parties may be used when all of the following hold:

- It is the vendor's own: shipped with the product and listed in its help output or command list, or issued to the user's account as a dedicated API key.
- A user can call it without Kiteon, with no credential the user does not already hold.
- Kiteon reads nothing of another application beyond vendor-issued configuration and the output that the entry point itself names for the session being run.
- The maintainer retires it if the vendor asks. A vendor can ask through the issue tracker or the contact in [SECURITY.md](../../SECURITY.md).

Everything else Kiteon calls is documented by the vendor or called in its official open-source release. [docs/backend-capability-matrix.md](../backend-capability-matrix.md) Section 7 lists every entry point with its evidence, and a new connector adds its row in the same change as its code.

### 2.2 Data-source neutrality

Kiteon transports and displays data on behalf of the user's own sessions, and does not vouch for where that data came from. Rule 1 binds all code Kiteon publishes, including bridges, adapters, presets, and mobile quota queries. For hosts, plug-ins, and custom commands the user installs, how their data is obtained is the user's responsibility: Kiteon does not bundle those components and does not vouch for what they do with the user's data.

---

## 3. Consequences

- What Kiteon connects to can be checked against one table instead of taken from a sentence.
- `zcode app-server` can change between vendor releases without notice.
- A vendor whose only quota interface is an undocumented account-session API gets no first-party integration.
- [docs/INCEPTION.md](../INCEPTION.md) §1.3, [docs/decisions.md](../decisions.md) Decisions 2 and 16, and the words "official public" in the public documents change together with this record.
