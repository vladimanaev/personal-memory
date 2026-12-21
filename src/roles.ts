import { ROLE_FIELDS, UNKNOWN_ROLE, type Frontmatter, type RoleField } from "./schema.js";

/**
 * Who does an open item, who receives it, and who raised it (#54). Pure helpers
 * for `add`, the role filters and the readers; the schema owns the fields and
 * their guards.
 */

/** The CLI flag for each role field. */
export const ROLE_FLAGS: Record<RoleField, string> = { owner: "owner", owed_to: "owed-to", raised_by: "raised-by" };
const ROLE_WORDS: Record<RoleField, string> = { owner: "owner", owed_to: "owed to", raised_by: "raised by" };
const ROLE_TYPES: readonly string[] = ["todo", "pending-decision"];
const SLUG = /^[a-z0-9][a-z0-9-]*$/;

/** The role keys of an entry's frontmatter: the three fields and their confidences. */
export type Roles = Partial<Pick<Frontmatter, RoleField | `${RoleField}_confidence`>>;

/** The role flags one `add` call was given, checked; nothing is merged yet. */
export interface RoleFlags {
  set: Partial<Record<RoleField, string>>;
  low: Partial<Record<RoleField, true>>;
}

export function parseRoleFlags(values: Record<string, unknown>): RoleFlags {
  const out: RoleFlags = { set: {}, low: {} };
  for (const field of ROLE_FIELDS) {
    const flag = ROLE_FLAGS[field];
    const v = values[flag] as string | undefined;
    const conf = values[`${flag}-confidence`] as string | undefined;
    if (v !== undefined) {
      const slug = v.trim();
      if (!slug) throw new Error(`--${flag} needs a slug, or ${UNKNOWN_ROLE}`);
      if (!SLUG.test(slug)) throw new Error(`--${flag} must be a lower-kebab slug (or ${UNKNOWN_ROLE}), got '${v}'`);
      out.set[field] = slug;
    }
    if (conf !== undefined) {
      if (v === undefined) throw new Error(`--${flag}-confidence needs --${flag} in the same call`);
      if (conf !== "low") throw new Error(`--${flag}-confidence takes only 'low' (leave it out when the role was stated)`);
      out.low[field] = true;
    }
  }
  return out;
}

/**
 * The role keys after this call. A flag replaces that role (and its
 * confidence: a role given again without `-confidence low` is now stated);
 * a role not named keeps the entry's own. An entry retyped out of the open
 * types drops the roles it inherited; a role given for it is refused.
 */
export function mergeRoles(flags: RoleFlags, target: Roles | undefined, type: string): Roles {
  const named = ROLE_FIELDS.filter((f) => flags.set[f] !== undefined);
  if (!ROLE_TYPES.includes(type)) {
    if (named.length) {
      throw new Error(`--${ROLE_FLAGS[named[0]!]} applies only to todo / pending-decision entries (this one is a ${type})`);
    }
    return {};
  }
  const out: Roles = {};
  for (const f of ROLE_FIELDS) {
    const given = flags.set[f];
    const slug = given ?? target?.[f];
    if (slug === undefined) continue;
    out[f] = slug;
    const low = given !== undefined ? flags.low[f] : target?.[`${f}_confidence`] === "low";
    if (low) out[`${f}_confidence`] = "low";
  }
  return out;
}

/**
 * The slugs a role adds to `people`, so every named role is also a person on
 * the entry: never `unknown`, and an `owed_to` that names one of the entry's
 * teams stays a team.
 */
export function rolePeople(roles: Roles, teams: readonly string[]): string[] {
  const out: string[] = [];
  for (const f of ROLE_FIELDS) {
    const slug = roles[f];
    if (!slug || slug === UNKNOWN_ROLE) continue;
    if (f === "owed_to" && teams.includes(slug)) continue;
    if (!out.includes(slug)) out.push(slug);
  }
  return out;
}

/** "owner ana-levi · owed to finance (low) · raised by boris-cohen", or "" with no roles. */
export function formatRoles(roles: Roles): string {
  return ROLE_FIELDS.filter((f) => roles[f])
    .map((f) => `${ROLE_WORDS[f]} ${roles[f]}${roles[`${f}_confidence`] === "low" ? " (low)" : ""}`)
    .join(" · ");
}

/** Only the role keys of an entry, for JSON readers; absent when it has none. */
export function rolesOf(e: Roles): Roles {
  const out: Roles = {};
  for (const f of ROLE_FIELDS) {
    if (e[f] !== undefined) out[f] = e[f];
    if (e[`${f}_confidence`] !== undefined) out[`${f}_confidence`] = e[`${f}_confidence`];
  }
  return out;
}
