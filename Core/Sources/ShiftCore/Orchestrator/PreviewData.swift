import Foundation

extension AppModel {
    /// Sample data covering every state a task or project can be in, for previews and UI work.
    /// Run the app with SHIFT_PREVIEW=1 to browse it.
    public static func preview() -> AppModel {
        let zen = Project(name: "UI Zen Garden", repoPath: "/Users/me/Sites/uizg", baseBranch: "main",
                          serverCommand: "pnpm dev --port $PORT")
        let fin = Project(name: "Fin.com", repoPath: "/Users/me/Sites/fin", baseBranch: "main",
                          defaultAgent: .codex, permissions: .manual)
        let tribe = Project(name: "Tribe.AI", repoPath: "/Users/me/Sites/tribe", baseBranch: "develop")

        func task(_ id: Int, _ title: String, _ status: TaskStatus, in project: Project = zen, prompts: [String],
                  description: String? = nil, summary: String? = nil, question: String? = nil,
                  blocked: String? = nil, activity: String? = nil, minutes: Double = 4) -> TaskItem {
            var task = TaskItem(id: id, projectID: project.id, title: title, status: status, agent: project.defaultAgent,
                                branch: "shift/\(id)", worktreePath: "/Users/me/.shift/worktrees/preview/\(id)",
                                sessionID: "preview", port: status == .merged ? nil : id,
                                prompts: prompts.map { Prompt(text: $0) }, summary: summary, question: question,
                                blockedReason: blocked, activity: activity,
                                workingSince: status == .working ? Date().addingTimeInterval(-60 * minutes) : nil,
                                mergedAt: status == .merged ? Date().addingTimeInterval(-3600) : nil)
            task.description = description
            return task
        }

        var tasks = [
            // Review: ready to test, and done but no longer merging cleanly.
            task(3001, "Tighter board item gap", .completed,
                 prompts: ["Board items are too far apart. Set the gap between items to 4px.", "Actually make it 8px"],
                 description: "Tightens the space between board items and makes the gap a single variable.",
                 summary: "Changed the spacing between board items from 16px to 8px and introduced --board-gap so spacing can be adjusted consistently."),
            task(3002, "Focused board column stays expanded", .conflict,
                 prompts: ["Keep the focused board column expanded when another column is hovered."],
                 description: "Keeps the focused column wide while you hover its neighbours.",
                 summary: "Focused column now keeps its expanded width while siblings are hovered."),

            // Working, including a follow-up the agent hasn't received yet, and a conflict being resolved.
            task(3003, "ListItem primary color", .working,
                 prompts: ["ListItem only has a danger boolean. Add color?: \"primary\" | \"danger\", keeping danger as an alias for color=\"danger\".",
                           "Don't touch the ListItem stories, I'll update them myself."],
                 description: "Lets ListItem take a primary colour alongside danger, without breaking existing uses.",
                 activity: "Updating ListItem styles…"),
            task(3007, "Card hover shadow", .working,
                 prompts: ["Cards need a subtle shadow on hover."],
                 description: "Adds a soft shadow to cards on hover, matching the design tokens.",
                 activity: "Merging main into the task branch…", minutes: 1),

            // Needs you: a decision, and (Manual permissions) an approval.
            task(3004, "Empty state behavior", .needsInput,
                 prompts: ["Add an empty state to the search results list."],
                 description: "Shows a friendly empty state in search results.",
                 question: "Should the empty state appear when there are no results at all, or also when filters produce zero matches?"),
            task(3006, "Relative comment dates", .needsInput,
                 prompts: ["Show relative dates on comments."],
                 description: "Shows comment dates as \"2 hours ago\" instead of timestamps."),

            // Blocked: environment problem, failed setup, interrupted by quitting, stopped by you.
            task(3005, "Fix OAuth callback", .blocked,
                 prompts: ["The OAuth callback 500s after login. Fix it."],
                 description: "Fixes the server error users hit right after signing in.",
                 blocked: "The development environment can't start because STRIPE_SECRET_KEY is unavailable in this worktree."),
            task(3008, "Upgrade to React 19", .blocked,
                 prompts: ["Upgrade the app to React 19."],
                 description: "Moves the app to React 19 and updates the libraries that depend on it.",
                 blocked: "Setup failed (exit code 1).\nERR_PNPM_OUTDATED_LOCKFILE  Cannot install with \"frozen-lockfile\" because pnpm-lock.yaml is not up to date with package.json"),
            task(3009, "Search keyboard shortcuts", .blocked,
                 prompts: ["Add ⌘K to open search and Esc to close it."],
                 description: "Opens search with ⌘K and closes it with Esc from anywhere in the app.",
                 blocked: TaskItem.interruptedReason),
            task(3010, "Table column resizing", .blocked,
                 prompts: ["Let users resize table columns by dragging the header edge."],
                 description: "Lets table columns be resized by dragging their header edge.",
                 blocked: TaskItem.stoppedReason),

            // History.
            task(2998, "SideNav rail polish", .merged,
                 prompts: ["SideNav: long labels overflow instead of truncating. Make every label truncate with an ellipsis."],
                 description: "Truncates long SideNav labels instead of letting them overflow.",
                 summary: "SideNav labels now truncate with an ellipsis."),

            // Second project (Codex, Manual permissions).
            task(4001, "Invoice PDF export", .working, in: fin,
                 prompts: ["Add a Download PDF button to invoices."],
                 description: "Adds a PDF download to each invoice.", activity: "Running tests…", minutes: 12),
            task(4002, "Currency formatting", .completed, in: fin,
                 prompts: ["Amounts should use the user's locale for currency formatting."],
                 description: "Formats amounts in the user's locale.",
                 summary: "Amounts now use Intl.NumberFormat with the user's locale; tests cover EUR, USD and JPY."),
            task(4003, "Stripe webhooks", .needsInput, in: fin,
                 prompts: ["Handle Stripe's invoice.paid webhook."],
                 description: "Marks invoices as paid when Stripe confirms payment."),
        ]
        // Paused by a usage limit, resetting in about 40 minutes.
        let reset = Date().addingTimeInterval(40 * 60)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "h:mma"
        let resetTime = format.string(from: reset).lowercased()
        tasks.append(task(3011, "Dark mode tokens", .blocked,
                          prompts: ["Add dark mode variants for every colour token."],
                          description: "Gives every colour token a dark mode value.",
                          blocked: "You've hit your 5-hour limit · resets \(resetTime) (\(TimeZone.current.identifier))"))
        tasks[4].options = ["Only when there are no results", "Also when filters match nothing"]
        tasks[6].options = ["Copy .env from the main repo in the setup command", "Use a test key from .env.example"]
        tasks[7].options = ["Run pnpm install without --frozen-lockfile in setup", "Update pnpm-lock.yaml as part of this task"]
        tasks[2].prompts[1].isPending = true
        tasks[3].isResolvingConflict = true
        tasks[5].approvalRequest = "Run `pnpm add date-fns`"
        tasks[13].approvalRequest = "Fetch https://docs.stripe.com/api/events/types"
        let model = AppModel(previewProjects: [zen, fin, tribe], tasks: tasks)
        model.pushStates = [zen.id: .init(remote: "origin", unpushed: 3), fin.id: .init(remote: "origin", unpushed: 0)]
        return model
    }

    /// Upbeat sample data for promotional screenshots: busy, healthy projects.
    /// Run the app with SHIFT_PREVIEW=promo to browse it. Projects are folders in ~/Sites (they need not exist);
    /// an `icon.svg` in one shows as its icon. `scripts/screenshots.sh` takes the website's screenshots from it.
    public static func promo() -> AppModel {
        let sites = NSHomeDirectory() + "/Sites/"
        let store = Project(name: "Storefront", repoPath: sites + "storefront", baseBranch: "main",
                            serverCommand: "pnpm dev --port $PORT")
        let api = Project(name: "Checkout API", repoPath: sites + "checkout-api", baseBranch: "main",
                          defaultAgent: .codex)
        let admin = Project(name: "Admin", repoPath: sites + "admin", baseBranch: "main")
        let docs = Project(name: "Docs", repoPath: sites + "docs", baseBranch: "main")

        func task(_ id: Int, _ title: String, _ status: TaskStatus, in project: Project = store, prompt: String,
                  followUps: [String] = [], description: String, summary: String? = nil, question: String? = nil,
                  activity: String? = nil, minutes: Double = 4) -> TaskItem {
            var task = TaskItem(id: id, projectID: project.id, title: title, status: status, agent: project.defaultAgent,
                                branch: "shift/\(id)", worktreePath: "/Users/sam/.shift/worktrees/storefront/\(id)",
                                sessionID: "preview", port: status == .merged ? nil : 3000 + id % 100,
                                prompts: ([prompt] + followUps).map { Prompt(text: $0) }, summary: summary,
                                question: question, activity: activity,
                                workingSince: status == .working ? Date().addingTimeInterval(-60 * minutes) : nil,
                                mergedAt: status == .merged ? Date().addingTimeInterval(-3600 * minutes) : nil)
            task.description = description
            return task
        }

        var tasks = [
            task(101, "Tighter board spacing", .completed,
                 prompt: "Board items feel too far apart. Tighten the gap and make it a single variable.",
                 followUps: ["8px is right on desktop, but keep 12px on phones.",
                             "Add a short note to the docs explaining the variable."],
                 description: "Tightens the space between board items and makes the gap one variable.",
                 summary: "Board items now sit 8px apart (12px on phones), set by a single --board-gap variable that is documented in docs/spacing.md."),
            task(102, "Dark mode for product pages", .completed,
                 prompt: "Product pages ignore dark mode. Make them follow the system appearance.",
                 description: "Product pages now follow the system's light or dark appearance.",
                 summary: "Product pages use the theme tokens and follow the system appearance; images get a subtle border in dark mode."),
            task(108, "Gift card balance", .completed,
                 prompt: "Let customers check a gift card's balance before paying with it.",
                 description: "Shows a gift card's remaining balance at checkout.",
                 summary: "Checkout shows the remaining balance as soon as a gift card code is entered."),
            task(103, "Wishlist button", .working,
                 prompt: "Add a heart button to product cards that saves the item to the wishlist.",
                 followUps: ["Fill the heart when the item is already saved, and let a second click remove it."],
                 description: "Lets shoppers save any product to their wishlist from the grid.",
                 activity: "Writing tests for WishlistButton…", minutes: 6),
            task(107, "Empty cart illustration", .needsInput,
                 prompt: "The empty cart page is just text. Make it friendlier.",
                 description: "Replaces the plain empty cart message with an illustration and suggestions.",
                 question: "Should the empty cart suggest recently viewed products, or this week's bestsellers?"),
            task(104, "Faster hero images", .working,
                 prompt: "The home page hero loads slowly. Serve responsive AVIF images with a blurred placeholder.",
                 description: "Serves smaller, responsive hero images with a blurred placeholder.",
                 activity: "Converting hero images to AVIF…", minutes: 3),
            task(105, "Saved addresses at checkout", .working,
                 prompt: "Returning customers should be able to pick a saved address at checkout.",
                 description: "Lets returning customers pick a saved address at checkout.",
                 activity: "Running the test suite…", minutes: 11),
            task(106, "⌘K product search", .working,
                 prompt: "Add a ⌘K command palette that searches products and categories.",
                 description: "Opens a quick product search from anywhere with ⌘K.",
                 activity: "Adding keyboard navigation to results…", minutes: 2),
            task(109, "Size guide on product pages", .working,
                 prompt: "Add a size guide link next to the size picker that opens a chart for that product type.",
                 description: "Adds a size chart shoppers can open from the size picker.",
                 activity: "Reading ProductOptions.tsx…", minutes: 1),
            task(98, "Sticky header on scroll", .merged,
                 prompt: "Keep the header visible when scrolling down long pages.",
                 description: "Keeps the header pinned while scrolling.", minutes: 2),
            task(97, "Fix cart total rounding", .merged,
                 prompt: "Cart totals are sometimes a cent off. Fix the rounding.",
                 description: "Totals are computed in cents, so they're never a cent off.", minutes: 5),
            task(96, "Free shipping progress bar", .merged,
                 prompt: "Show how much more to spend for free shipping in the cart.",
                 description: "Shows how far the cart is from free shipping.", minutes: 20),
            task(95, "Product image zoom", .merged,
                 prompt: "Let shoppers zoom into product photos on hover and pinch.",
                 description: "Zooms product photos on hover and pinch.", minutes: 26),
            task(94, "Back in stock emails", .merged,
                 prompt: "Let shoppers ask for an email when a sold out item is back.",
                 description: "Emails shoppers when a sold out item returns.", minutes: 48),

            task(201, "Retry failed webhooks", .working, in: api,
                 prompt: "Retry failed outgoing webhooks with exponential backoff.",
                 description: "Retries failed webhooks with backoff instead of dropping them.",
                 activity: "Updating the delivery worker…", minutes: 8),
            task(202, "Rate limit by API key", .completed, in: api,
                 prompt: "Rate limit requests per API key, 100 per minute.",
                 description: "Limits each API key to 100 requests a minute.",
                 summary: "Added a per-key token bucket in Redis; responses include RateLimit headers and 429s when exceeded."),
            task(203, "Idempotency keys for payments", .working, in: api,
                 prompt: "Accept an Idempotency-Key header on POST /payments so retries never charge twice.",
                 description: "Makes payment requests safe to retry.",
                 activity: "Adding the idempotency table migration…", minutes: 4),

            task(301, "Bulk edit product prices", .working, in: admin,
                 prompt: "Let staff select several products and change their prices at once.",
                 description: "Changes the price of many products in one step.",
                 activity: "Building the bulk edit sheet…", minutes: 7),
            task(302, "Export orders as CSV", .completed, in: admin,
                 prompt: "Add an Export button to the orders table that downloads the filtered orders as CSV.",
                 description: "Downloads the orders in view as a CSV file.",
                 summary: "The orders table has an Export button that downloads the current filter as CSV."),
            task(303, "Refund reason field", .working, in: admin,
                 prompt: "Require a reason when staff refund an order, and show it in the order timeline.",
                 description: "Records why each refund was made.",
                 activity: "Updating the refund dialog…", minutes: 2),

            task(401, "Search across all guides", .working, in: docs,
                 prompt: "Add full-text search across every guide.",
                 description: "Adds full-text search across every guide.",
                 activity: "Building the search index…", minutes: 5),
            task(402, "Copy button on code blocks", .working, in: docs,
                 prompt: "Add a copy button to every code block.",
                 description: "Copies a code block with one click.",
                 activity: "Styling the button…", minutes: 3),
        ]
        tasks[4].options = ["Recently viewed products", "This week's bestsellers"]
        let model = AppModel(previewProjects: [store, api, admin, docs], tasks: tasks)
        model.pushStates = [store.id: .init(remote: "origin", unpushed: 2), api.id: .init(remote: "origin", unpushed: 0)]
        return model
    }

    /// Preview servers: blocked tasks show a stopped server, to show that state.
    static func previewServerRunning(_ task: TaskItem?) -> Bool {
        guard let task, task.port != nil else { return false }
        return task.status != .blocked
    }

    static let previewServerLog = """
        > uizg@0.1.0 dev
        > vite --port 3005

        Error: Missing environment variable STRIPE_SECRET_KEY
            at loadConfig (src/server/config.ts:14:11)
        Process exited with code 1
        """

    /// A small diff for finished preview tasks: modified files, an added file and a binary one.
    static func previewDiff(_ task: TaskItem?) -> [FileDiff] {
        guard let task, [.completed, .conflict, .merged].contains(task.status) else { return [] }
        let css = FileDiff(change: FileChange(path: "src/styles/board.css", kind: .modified, additions: 4, deletions: 1), hunks: [
            DiffHunk(header: "@@ -1,3 +1,6 @@", lines: [
                DiffLine(kind: .added, text: ":root {", newNumber: 1),
                DiffLine(kind: .added, text: "  --board-gap: 8px;", newNumber: 2),
                DiffLine(kind: .added, text: "}", newNumber: 3),
                DiffLine(kind: .context, text: ".board {", oldNumber: 1, newNumber: 4),
                DiffLine(kind: .removed, text: "  gap: 16px;", oldNumber: 2),
                DiffLine(kind: .added, text: "  gap: var(--board-gap);", newNumber: 5),
                DiffLine(kind: .context, text: "}", oldNumber: 3, newNumber: 6),
            ]),
        ])
        let tsx = FileDiff(change: FileChange(path: "src/components/BoardItem.tsx", kind: .modified, additions: 2, deletions: 2), hunks: [
            DiffHunk(header: "@@ -8,4 +8,4 @@ export function BoardItem({ item }: Props) {", lines: [
                DiffLine(kind: .context, text: "  return (", oldNumber: 8, newNumber: 8),
                DiffLine(kind: .removed, text: "    <div className=\"board-item\" style={{ margin: 8 }}>", oldNumber: 9),
                DiffLine(kind: .removed, text: "      {item.title}", oldNumber: 10),
                DiffLine(kind: .added, text: "    <div className=\"board-item\">", newNumber: 9),
                DiffLine(kind: .added, text: "      <span className=\"board-item__title\">{item.title}</span>", newNumber: 10),
                DiffLine(kind: .context, text: "    </div>", oldNumber: 11, newNumber: 11),
            ]),
        ])
        let doc = FileDiff(change: FileChange(path: "docs/spacing.md", kind: .added, additions: 3), hunks: [
            DiffHunk(header: "@@ -0,0 +1,3 @@", lines: [
                DiffLine(kind: .added, text: "# Spacing", newNumber: 1),
                DiffLine(kind: .added, text: "", newNumber: 2),
                DiffLine(kind: .added, text: "Board spacing is controlled by `--board-gap`.", newNumber: 3),
            ]),
        ])
        let image = FileDiff(change: FileChange(path: "public/board-preview.png", kind: .added, isBinary: true), hunks: [])
        return [css, tsx, doc, image]
    }
}
