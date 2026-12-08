//! What Settings › Connections offers on Windows (`ConnectionCatalog`): Google's services through their REST
//! APIs, and each other service's own remote MCP server with an OAuth sign-in Sayzen registers for on the spot.
//! Apple's Calendar, Reminders and Mail are Mac-only and left out. Names are the services' own; what each does is
//! worded in i18n/en/settings.json under connections.about.<id>.

use super::google::Service;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind { Google(Service), Remote(&'static str) }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Entry {
    pub id: &'static str,
    pub name: &'static str,
    pub kind: Kind,
    pub category: &'static str,
    /// Where to read about it, opened from its menu.
    pub site: &'static str,
}

impl Entry {
    pub fn google(&self) -> Option<Service> { match self.kind { Kind::Google(service) => Some(service), Kind::Remote(_) => None } }
}

const fn remote(id: &'static str, name: &'static str, url: &'static str, category: &'static str, site: &'static str) -> Entry {
    Entry { id, name, kind: Kind::Remote(url), category, site }
}

/// In the Mac's order. Each remote server here advertised dynamic client registration when the Mac's catalog was
/// checked (2026-10-26), so Sayzen can sign in without being registered with the service first.
pub const ENTRIES: [Entry; 17] = [
    Entry { id: "gmail", name: "Gmail", kind: Kind::Google(Service::Gmail), category: "mail", site: "https://mail.google.com" },
    Entry { id: "google-calendar", name: "Google Calendar", kind: Kind::Google(Service::Calendar), category: "mail", site: "https://calendar.google.com" },
    Entry { id: "google-drive", name: "Google Drive", kind: Kind::Google(Service::Drive), category: "files", site: "https://drive.google.com" },
    remote("notion", "Notion", "https://mcp.notion.com/mcp", "files", "https://www.notion.com"),
    remote("linear", "Linear", "https://mcp.linear.app/mcp", "work", "https://linear.app"),
    remote("atlassian", "Jira and Confluence", "https://mcp.atlassian.com/v1/mcp", "work", "https://www.atlassian.com"),
    remote("todoist", "Todoist", "https://ai.todoist.net/mcp", "work", "https://todoist.com"),
    remote("intercom", "Intercom", "https://mcp.intercom.com/mcp", "work", "https://www.intercom.com"),
    remote("zapier", "Zapier", "https://mcp.zapier.com/api/mcp/mcp", "work", "https://zapier.com"),
    remote("figma", "Figma", "https://mcp.figma.com/mcp", "design", "https://www.figma.com"),
    remote("canva", "Canva", "https://mcp.canva.com/mcp", "design", "https://www.canva.com"),
    remote("webflow", "Webflow", "https://mcp.webflow.com/mcp", "design", "https://webflow.com"),
    remote("vercel", "Vercel", "https://mcp.vercel.com", "developer", "https://vercel.com"),
    remote("sentry", "Sentry", "https://mcp.sentry.dev/mcp", "developer", "https://sentry.io"),
    remote("supabase", "Supabase", "https://mcp.supabase.com/mcp", "developer", "https://supabase.com"),
    remote("stripe", "Stripe", "https://mcp.stripe.com", "business", "https://stripe.com"),
    remote("paypal", "PayPal", "https://mcp.paypal.com/mcp", "business", "https://www.paypal.com"),
];

pub fn entry(id: &str) -> Option<&'static Entry> { ENTRIES.iter().find(|e| e.id == id) }
