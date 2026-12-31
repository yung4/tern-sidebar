-- Which pull requests and tickets each chat is about, and how the pull requests are doing.
-- Its main link is kept by pane id: a chat's branch is read with git, and GitHub is asked through
-- `gh`. chats.py finds the others it worked on, in Claude's own files.

local LINEAR = "https://linear.app/ironsite/issue/"
local TEAM = "SW" -- the ticket prefix, in upper case

local GIT_S = 5
local GITHUB_S = 60
local STALE_S = 15 -- a hover asks again after this
local CHATS_S = 5 -- while a chat works
local CHATS_IDLE_S = 60
local BUSY_S = 12 -- a chat that worked this recently may be the one that switched the branch

-- kind: "manual" (set by hand), "branch" (it switched the shared checkout to it), "worktree",
-- or "title" (its name has a ticket). kind "manual" with nothing else means no link at all.
type Link = { kind: string, repo: string?, branch: string?, oid: string?, ticket: string?, pr: number? }
type Repo = { repo: string?, top: string, main: boolean, branch: string?, oid: string }

local links: { [string]: Link } = tern.kv.get("links") or {}
local repos: { [string]: Repo } = {} -- by folder
local last_branch: { [string]: string } = {} -- of each shared checkout
local busy_at: { [string]: number } = {}
local found: { [string]: any } = {} -- a request's key → its pull request, or false
local known: { [string]: any } = {} -- every pull request seen, by address
-- What a pull request is stacked on (the one its base branch is of), and what is on it.
local near: { [string]: { base: string?, next: { string } } } = {}
local STACK_MAX = 30
local titles: { [string]: string } = {} -- of tickets, as Linear's comments on pull requests give them
local asked = "" -- what had no answer yet when GitHub was last asked
local git_at, github_at = 0, 0
local git_busy, github_busy = false, false

-- What chats.py found, by pane id, and each chat's session, for when Tern no longer says.
type Work = {
	session: string, prs: { { repo: string, number: number } }, tickets: { string },
	said_prs: { { repo: string, number: number } }, said_tickets: { string }, -- newest first
	maybe_prs: { number }, branches: { { repo: string, name: string } }, -- numbers without "PR", and what it made
	links: { { url: string, title: string } },
	files: { { path: string?, url: string?, title: string? } }, -- a url for a published one
}
local SAID_MAX = 20 -- of each kind of mention
local work: { [string]: Work } = {}
-- What you said of a suggested link, by session: "yes" or "no" for "pr owner/repo#1", "ticket RES-1"
-- or "branch owner/repo name".
local judged: { [string]: { [string]: string } } = tern.kv.get("judged") or {}
local MAYBE_MAX = 10 -- of the numbers
local sessions: { [string]: string } = tern.kv.get("chat_sessions") or {}
local chats_at, chats_busy, chats_asked = 0, false, ""

local M = {}

local function same(a: Link?, b: Link): boolean
	return a ~= nil and a.kind == b.kind and a.repo == b.repo and a.branch == b.branch
		and a.oid == b.oid and a.ticket == b.ticket and a.pr == b.pr
end

local function set(pane: string, link: Link?)
	if link and same(links[pane], link) then
		return
	end
	links[pane] = link
	tern.kv.set("links", links)
end

local function ticket_in(text: string?): string?
	local n = string.match(" " .. string.upper(text or ""), "%W" .. TEAM .. "%-(%d+)")
	return if n then TEAM .. "-" .. n else nil
end

-- A worktree's folder is often named after its ticket, like ironsite-sw5841.
local function ticket_of_folder(path: string): string?
	local name = string.upper(string.match(path, "([^/]+)/*$") or "")
	local n = string.match(name, "%W" .. TEAM .. "%-?(%d%d+)")
	return if n then TEAM .. "-" .. n else nil
end

local function own_branch(branch: string?): boolean
	return branch ~= nil and branch ~= "main" and branch ~= "master" and branch ~= "develop"
end

-- Works out a chat's link from where it is, then from its name; otherwise it keeps the one it has.
local function detect(pane: string, cwd: string, title: string)
	local old = links[pane]
	if old and old.kind == "manual" then
		return
	end
	local at = repos[cwd]
	if at and not at.main then
		local ticket = ticket_of_folder(at.top)
		if own_branch(at.branch) then
			set(pane, { kind = "worktree", repo = at.repo, branch = at.branch, ticket = ticket_in(at.branch) or ticket })
			return
		elseif not at.branch then
			set(pane, { kind = "worktree", repo = at.repo, oid = if ticket then nil else at.oid, ticket = ticket })
			return
		end
	end
	if old and old.kind == "branch" then
		return
	end
	local ticket = ticket_in(title)
	if ticket and at then
		set(pane, { kind = "title", repo = at.repo, ticket = ticket })
	end
end

-- The shared checkout's branch says nothing about the chats in it, except to the one that
-- was working when it changed.
local function branch_changed(top: string, at: Repo, chats)
	local worked = nil
	for _, chat in chats do
		local there = repos[chat.cwd]
		if there and there.top == top and os.time() - (busy_at[chat.pane] or 0) <= BUSY_S then
			if worked then
				return -- two could have done it
			end
			worked = chat.pane
		end
	end
	if worked and not (links[worked] and links[worked].kind == "manual") then
		set(worked, { kind = "branch", repo = at.repo, branch = at.branch, ticket = ticket_in(at.branch) })
	end
end

local GIT = [[for d in "$@"; do
	r=$(/usr/bin/git -C "$d" rev-parse --path-format=absolute --show-toplevel --git-dir --git-common-dir HEAD --abbrev-ref HEAD 2>/dev/null) || continue
	u=$(/usr/bin/git -C "$d" config --get remote.origin.url)
	printf '%s\n%s\n%s\n\n' "$d" "$r" "$u"
done]]

local function read_git(chats)
	local command, seen = { "/bin/sh", "-c", GIT, "git" }, {}
	for _, chat in chats do
		if chat.cwd ~= "" and not seen[chat.cwd] then
			seen[chat.cwd] = true
			table.insert(command, chat.cwd)
		end
	end
	if #command == 4 then
		return
	end
	git_busy = true
	tern.process.run(command, { timeout_ms = 10000 }, function(result)
		git_busy = false
		local now = {}
		for block in string.gmatch(result.stdout or "", "(.-)\n\n") do
			local dir, top, git, common, oid, branch, url = string.match(
				block, "^\n*([^\n]+)\n([^\n]+)\n([^\n]+)\n([^\n]+)\n([^\n]+)\n([^\n]+)\n?([^\n]*)"
			)
			if dir then
				local repo = string.match(url, "github%.com[:/]+([%w%-_.]+/[%w%-_.]+)")
				now[dir] = {
					repo = if repo then string.gsub(repo, "%.git$", "") else nil,
					top = top, main = git == common, oid = oid,
					branch = if branch == "HEAD" then nil else branch,
				}
			end
		end
		repos = now
		local checked = {}
		for _, at in now do
			if at.main and not checked[at.top] then
				checked[at.top] = true
				local before, branch = last_branch[at.top], at.branch or ""
				last_branch[at.top] = branch
				if before and before ~= branch and own_branch(at.branch) then
					branch_changed(at.top, at, chats)
				end
			end
		end
	end)
end

local PYTHON = 'PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:$PATH" exec python3 -I "$@"'

local function read_chats(chats, refresh)
	local command = { "/bin/sh", "-c", PYTHON, "python3", tern.plugin.dir .. "/chats.py" }
	for _, chat in chats do
		table.insert(command, chat.pane .. ":" .. (chat.pid or "") .. ":" .. (sessions[chat.pane] or ""))
	end
	chats_busy = true
	tern.process.run(command, { timeout_ms = 20000 }, function(result, later)
		chats_busy = false
		local ok, answer = pcall(tern.json.decode, result.stdout)
		if not ok or type(answer) ~= "table" or type(answer.chats) ~= "table" then
			print("couldn't read the chats", result.status, string.sub(result.stderr or "", -300))
			return
		end
		work = answer.chats
		for ticket, title in answer.titles do
			titles[ticket] = title
		end
		local now, changed = {}, false
		for _, chat in chats do
			local found_one = work[chat.pane]
			now[chat.pane] = if found_one then found_one.session else sessions[chat.pane]
			changed = changed or now[chat.pane] ~= sessions[chat.pane]
		end
		for pane in sessions do
			changed = changed or now[pane] == nil
		end
		if changed then
			sessions = now
			tern.kv.set("chat_sessions", sessions)
		end
		if later then
			refresh(later)
		end
	end)
end

-- What to ask GitHub for a link: a key, and the query for it.
local function request(link: Link): (string?, string?)
	local owner, name = string.match(link.repo or "", "^([^/]+)/(.+)$")
	if not owner then
		return nil, nil
	end
	local q = tern.json.encode
	local repo = "repository(owner:" .. q(owner) .. ",name:" .. q(name) .. ")"
	if link.pr then
		return "pr " .. link.repo .. " " .. link.pr, repo .. "{pullRequest(number:" .. link.pr .. "){...P}}"
	elseif link.branch then
		return "branch " .. link.repo .. " " .. link.branch, repo .. "{pullRequests(headRefName:" .. q(link.branch)
			.. ",first:5,orderBy:{field:CREATED_AT,direction:DESC}){nodes{...P}}}"
	elseif link.ticket then
		return "ticket " .. link.repo .. " " .. link.ticket, "search(type:ISSUE,first:10,query:"
			.. q("repo:" .. link.repo .. " is:pr " .. link.ticket) .. "){nodes{...P}}"
	elseif link.oid then
		return "commit " .. link.repo .. " " .. link.oid, repo .. "{object(oid:" .. q(link.oid)
			.. "){...on Commit{associatedPullRequests(first:5){nodes{...P}}}}}"
	end
	return nil, nil
end

local FIELDS = [[fragment P on PullRequest{number title url state isDraft isInMergeQueue reviewDecision headRefName headRefOid baseRefName isCrossRepository
timelineItems(last:5,itemTypes:[BASE_REF_CHANGED_EVENT,AUTOMATIC_BASE_CHANGE_SUCCEEDED_EVENT]){nodes{
...on BaseRefChangedEvent{was:previousRefName} ...on AutomaticBaseChangeSucceededEvent{was:oldBase}}}
latestOpinionatedReviews(first:20){nodes{state}} comments(first:20){nodes{body}}
commits(last:1){nodes{commit{statusCheckRollup{state contexts(first:1){
checkRunCountsByState{state count} statusContextCountsByState{state count}}}}}}}]]

local FAILED = { FAILURE = true, ERROR = true, TIMED_OUT = true, STARTUP_FAILURE = true, ACTION_REQUIRED = true }

local function is_map(value): boolean
	return type(value) == "table"
end

-- reviewDecision is empty in a repo that doesn't require reviews, so then read them.
local function review_of(p): string?
	if type(p.reviewDecision) == "string" then
		return p.reviewDecision
	end
	local decision = nil
	for _, review in if is_map(p.latestOpinionatedReviews) then p.latestOpinionatedReviews.nodes else {} do
		if review.state == "CHANGES_REQUESTED" then
			return review.state
		elseif review.state == "APPROVED" then
			decision = review.state
		end
	end
	return decision
end

local ENTITIES = { ["&lt;"] = "<", ["&gt;"] = ">", ["&quot;"] = '"', ["&#39;"] = "'", ["&amp;"] = "&" }

-- Linear's bot comments on a pull request with a link to each of its tickets: "SW-1234 Title".
local function read_titles(p)
	for _, comment in if is_map(p.comments) then p.comments.nodes else {} do
		if string.find(comment.body, "<!-- linear-linkback -->", 1, true) then
			for ticket, title in string.gmatch(comment.body, '<a href="https://linear%.app/[^"]+">(%u+%-%d+) ([^<]+)</a>') do
				titles[ticket] = string.gsub(title, "&#?%w+;", ENTITIES)
			end
		end
	end
end

-- The branch it is stacked on. Once that one merges GitHub moves it to main, so then it is the
-- last one it had before; the second value says so.
local function base_of(p): (string, boolean)
	local events = if is_map(p.timelineItems) then p.timelineItems.nodes else {}
	if not own_branch(p.baseRefName) then
		for i = #events, 1, -1 do
			if own_branch(events[i].was) then
				return events[i].was, true
			end
		end
	end
	return p.baseRefName, false
end

local function summary(p)
	read_titles(p)
	local state = if p.state == "MERGED" then "merged"
		elseif p.state == "CLOSED" then "closed"
		elseif p.isInMergeQueue == true then "merging"
		elseif p.isDraft == true then "draft"
		else "open"
	local parts = {} -- the icon says the state
	local badge = ""
	if state ~= "merged" and state ~= "closed" then
		local commit = is_map(p.commits) and p.commits.nodes[1]
		local rollup = commit and commit.commit.statusCheckRollup
		local checks = if is_map(rollup) then rollup.state else nil
		if checks == "FAILURE" or checks == "ERROR" then
			badge = "bad"
			local failed = 0
			for _, list in { rollup.contexts.checkRunCountsByState, rollup.contexts.statusContextCountsByState } do
				if is_map(list) then
					for _, c in list do
						failed += if FAILED[c.state] then c.count else 0
					end
				end
			end
			table.insert(parts, if failed == 0 then "Checks failed" else failed .. (if failed == 1 then " check failed" else " checks failed"))
		elseif checks == "PENDING" or checks == "EXPECTED" then
			badge = "busy"
			table.insert(parts, "Checks running")
		elseif checks == "SUCCESS" then
			table.insert(parts, "Checks passed")
		end
		local review = review_of(p)
		if review == "CHANGES_REQUESTED" then
			badge = "bad"
			table.insert(parts, "Changes requested")
		elseif review == "APPROVED" then
			if state == "open" and badge == "" then
				badge = "ready"
			end
			table.insert(parts, "Approved")
		elseif review == "REVIEW_REQUIRED" then
			table.insert(parts, "Needs review")
		end
	end
	local base, moved = base_of(p)
	local result = {
		head = p.headRefName, base = base, moved = moved, fork = p.isCrossRepository == true,
		number = p.number, title = p.title, url = p.url, state = state, badge = badge,
		line = table.concat(parts, " · "), ticket = ticket_in(p.title) or ticket_in(p.headRefName),
	}
	known[p.url] = result
	return result
end

-- The one to show of those that match: an open one before a closed one, then the newest.
local function pick(link: Link, answer)
	local list = answer.nodes
	if is_map(answer.pullRequest) then
		list = { answer.pullRequest }
	elseif is_map(answer.pullRequests) then
		list = answer.pullRequests.nodes
	elseif is_map(answer.object) and is_map(answer.object.associatedPullRequests) then
		list = answer.object.associatedPullRequests.nodes
	end
	local best, best_rank = nil, -1
	for _, p in if is_map(list) then list else {} do
		local fits = link.pr or link.branch
			or (link.ticket and (ticket_in(p.title) == link.ticket or ticket_in(p.headRefName) == link.ticket))
			or (link.oid and p.headRefOid == link.oid)
		if fits and p.number then
			local rank = p.number + (if p.state == "OPEN" then 2e9 elseif p.state == "MERGED" then 1e9 else 0)
			if rank > best_rank then
				best, best_rank = p, rank
			end
		end
	end
	return if best then summary(best) else false
end

local function live(pr): boolean
	return pr.state ~= "merged" and pr.state ~= "closed"
end

-- Asks for a pull request's neighbors in its stack: what its base branch is of, and what has its
-- own branch as base.
local function near_query(pr): string?
	local owner, name = string.match(pr.url, "github%.com/([^/]+)/([^/]+)/pull/")
	if not owner or pr.fork then
		return nil
	end
	local q = tern.json.encode
	local parts = {}
	if own_branch(pr.base) then
		table.insert(parts, "base:pullRequests(first:5,orderBy:{field:CREATED_AT,direction:DESC},headRefName:" .. q(pr.base) .. "){nodes{...P}}")
	end
	if own_branch(pr.head) then
		table.insert(parts, "next:pullRequests(first:10,baseRefName:" .. q(pr.head) .. "){nodes{...P}}")
	end
	if #parts == 0 then
		return nil
	end
	return "repository(owner:" .. q(owner) .. ",name:" .. q(name) .. "){" .. table.concat(parts, " ") .. "}"
end

local STATE_RANK = { OPEN = 3, MERGED = 2, CLOSED = 1 }

local function read_near(url: string, answer)
	local at = { base = nil, next = {} }
	local best = 0
	for _, p in if is_map(answer.base) then answer.base.nodes else {} do
		-- One moved to main while its old base is still open was taken off the stack.
		local fits = p.isCrossRepository ~= true and p.url ~= url and (p.state == "MERGED" or not known[url].moved)
		if fits and STATE_RANK[p.state] > best then
			best = STATE_RANK[p.state]
			at.base = summary(p).url
		end
	end
	for _, p in if is_map(answer.next) then answer.next.nodes else {} do
		if p.url ~= url then
			table.insert(at.next, summary(p).url)
		end
	end
	near[url] = at
end

-- The stack a pull request is in, as far as it is known: its lowest one, and by address each one
-- with what is on it. Calls `each` with every one.
local function around(pr, each): (any, { [string]: { any } })
	local root = pr
	local under = { [pr.url] = true }
	each(pr)
	while near[root.url] and near[root.url].base do
		local below = known[near[root.url].base]
		if not below or under[below.url] then
			break
		end
		under[below.url] = true
		root = below
		each(root)
	end
	-- What is on each, from both sides: one moved to main since is only known from its own.
	local on, placed = {}, { [root.url] = true }
	local todo, count = { root }, 1
	while #todo > 0 do
		local at = table.remove(todo, 1)
		on[at.url] = {}
		local urls = if near[at.url] then table.clone(near[at.url].next) else {}
		for url in under do
			if near[url] and near[url].base == at.url then
				table.insert(urls, url)
			end
		end
		for _, url in urls do
			if known[url] and not placed[url] and count < STACK_MAX then
				placed[url] = true
				count += 1
				table.insert(on[at.url], known[url])
				table.insert(todo, known[url])
				if not under[url] then
					each(known[url])
				end
			end
		end
	end
	return root, on
end

local GH = 'PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" exec gh api graphql -f query="$1"'

local function read_github(wanted, refresh)
	local parts, keys = {}, {}
	for key, item in wanted do
		table.insert(keys, key)
		table.insert(parts, "q" .. #keys .. ":" .. item.query)
	end
	github_busy = true
	local query = "query{" .. table.concat(parts, "\n") .. "}\n" .. FIELDS
	tern.process.run({ "/bin/sh", "-c", GH, "gh", query }, { timeout_ms = 20000 }, function(result, later)
		github_busy = false
		-- One bad part (a deleted repo, say) still answers the others.
		local ok, answer = pcall(tern.json.decode, result.stdout)
		if not ok or not is_map(answer) or not is_map(answer.data) then
			print("GitHub didn't answer", result.status, string.sub(result.stderr or "", 1, 200))
			return
		end
		for i, key in keys do
			local part = answer.data["q" .. i]
			if is_map(part) then
				local near_url = wanted[key].near
				local fine, pr
				if near_url then
					fine, pr = pcall(read_near, near_url, part)
				else
					fine, pr = pcall(pick, wanted[key].link, part)
				end
				if near_url and fine then
					continue
				elseif fine then
					found[key] = pr
				else
					print("couldn't read a pull request", pr)
				end
			end
		end
		if later then
			refresh(later)
		end
	end)
end

-- A chat's main link, then the pull requests it worked on. "none" set by hand means none of them.
local function all_links(pane: string): { Link }
	local link = links[pane]
	if link and link.kind == "manual" and not link.pr and not link.ticket then
		return {}
	end
	local all = { link }
	for _, pr in if work[pane] then work[pane].prs else {} do
		table.insert(all, { kind = "chat", repo = pr.repo, pr = pr.number })
	end
	for key, answer in judged[sessions[pane] or ""] or {} do
		if answer == "yes" then
			local repo, number = string.match(key, "^pr (%S+)#(%d+)$")
			if repo then
				table.insert(all, { kind = "chat", repo = repo, pr = tonumber(number) })
			end
			local its, branch = string.match(key, "^branch (%S+) (%S+)$")
			if its then
				table.insert(all, { kind = "chat", repo = its, branch = branch })
			end
		end
	end
	return all
end

-- What may be the chat's: a link to ask GitHub about, and how it is judged.
local function maybe_links(pane: string, cwd: string): { { link: Link, key: string } }
	local all = {}
	local mine, main = work[pane], links[pane]
	if not mine or (main and main.kind == "manual" and not main.pr and not main.ticket) then
		return all
	end
	local seen = {}
	local function branch(repo: string?, name: string?)
		local key = "branch " .. (repo or "") .. " " .. (name or "")
		if repo and own_branch(name) and not seen[key] then
			seen[key] = true
			table.insert(all, { link = { kind = "said", repo = repo, branch = name }, key = key })
		end
	end
	if main and (main.kind == "worktree" or main.kind == "branch") then
		branch(main.repo, main.branch)
	end
	for _, one in mine.branches do
		branch(one.repo, one.name)
	end
	local here = repos[cwd] and repos[cwd].repo or (mine.prs[1] and mine.prs[1].repo)
	for i, number in if here then mine.maybe_prs else {} do
		if i <= MAYBE_MAX then
			table.insert(all, { link = { kind = "said", repo = here, pr = number }, key = "pr " .. here .. "#" .. number })
		end
	end
	return all
end

-- The pull requests a chat only mentions. One given as just a number is taken to be in its repo.
local function said_links(pane: string, cwd: string): { Link }
	local all = {}
	local mine = work[pane]
	local here = repos[cwd] and repos[cwd].repo or (mine and mine.prs[1] and mine.prs[1].repo)
	for _, pr in if mine then mine.said_prs else {} do
		local repo = if pr.repo ~= "" then pr.repo else here
		if repo and #all < SAID_MAX then
			table.insert(all, { kind = "said", repo = repo, pr = pr.number })
		end
	end
	return all
end

-- Called on every refresh with the chats there are: { pane, pid, cwd, title, busy }. `front` is
-- the one whose mentions are shown, so GitHub isn't asked about the others'.
function M.update(chats, front: number?, refresh)
	local now = os.time()
	local worked, who = false, {}
	for _, chat in chats do
		if chat.busy then
			busy_at[chat.pane] = now
		end
		-- a little after it stops, too, for the last of what it wrote
		worked = worked or now - (busy_at[chat.pane] or 0) <= CHATS_S * 2
		table.insert(who, chat.pane .. ":" .. (chat.pid or ""))
		detect(chat.pane, chat.cwd, chat.title)
	end
	if not git_busy and now - git_at >= GIT_S then
		git_at = now
		read_git(chats)
	end
	local names = table.concat(who, " ")
	if #chats > 0 and not chats_busy
		and (names ~= chats_asked or now - chats_at >= (if worked then CHATS_S else CHATS_IDLE_S)) then
		chats_at, chats_asked = now, names
		read_chats(chats, refresh)
	end
	local wanted, keys = {}, {}
	local missing, new = {}, {} -- the ones with no answer yet
	for _, chat in chats do
		local all = all_links(chat.pane)
		if chat.pane == tostring(front) then
			table.move(said_links(chat.pane, chat.cwd), 1, SAID_MAX, #all + 1, all)
			local answers = judged[sessions[chat.pane] or ""] or {}
			for _, maybe in maybe_links(chat.pane, chat.cwd) do
				if not answers[maybe.key] then
					table.insert(all, maybe.link)
				end
			end
		end
		for _, link in all do
			local key, query = request(link)
			local pr = key and found[key]
			local settled = if link.kind == "said" then pr == false or (pr and (pr.state == "merged" or pr.state == "closed"))
				else link.kind == "chat" and pr and pr.state == "merged"
			if key and not settled and not wanted[key] then
				wanted[key] = { query = query, link = link }
				if pr == nil then
					missing[key] = wanted[key]
					table.insert(new, key)
				end
				table.insert(keys, key)
			end
		end
	end
	for _, pr in if front then M.get(front) else {} do
		around(pr, function(one)
			local key = "near " .. one.url
			local query = not wanted[key] and (live(one) or not near[one.url]) and near_query(one)
			if query then
				wanted[key] = { query = query, near = one.url }
				table.insert(keys, key)
				if not near[one.url] then -- one more step along the stack
					missing[key] = wanted[key]
					table.insert(new, key)
				end
			end
		end)
	end
	if github_busy or #keys == 0 then
		return
	end
	table.sort(new)
	local names_new = table.concat(new, "\n")
	if now - github_at >= GITHUB_S then
		github_at, asked = now, names_new
		read_github(wanted, refresh)
	elseif #new > 0 and names_new ~= asked then
		asked = names_new -- once; after that they wait for the next full round
		read_github(missing, refresh)
	end
end

-- The next update asks GitHub again, unless it just did.
function M.freshen()
	if os.time() - github_at >= STALE_S then
		github_at = 0
	end
end

local RANK = { open = 1, merging = 1, draft = 1, merged = 2, closed = 3 }

-- The pull requests and tickets a chat worked on, as far as they are known, its main ones first.
-- The other pull requests go open, merged, closed, and newest first.
function M.get(pane: number): ({ any }, { { id: string, title: string } })
	local name = tostring(pane)
	local main = links[name]
	local prs, seen = {}, {}
	local first = nil
	for _, link in all_links(name) do
		local key = request(link)
		local pr = key and found[key]
		if pr and not seen[pr.url] then
			seen[pr.url] = true
			table.insert(prs, pr)
			first = first or (link == main and pr) or nil
		end
	end
	table.sort(prs, function(a, b)
		if a == first or b == first then
			return a == first and b ~= first
		elseif RANK[a.state] ~= RANK[b.state] then
			return RANK[a.state] < RANK[b.state]
		end
		return a.number > b.number
	end)
	local tickets, has = {}, {}
	local function add(ticket: string?)
		if ticket and not has[ticket] then
			has[ticket] = true
			table.insert(tickets, { id = ticket, title = titles[ticket] or "" })
		end
	end
	add(main and main.ticket)
	for _, pr in prs do
		add(pr.ticket)
	end
	if not (main and main.kind == "manual" and not main.pr and not main.ticket) then
		for _, ticket in if work[name] then work[name].tickets else {} do
			add(ticket)
		end
		for key, answer in judged[sessions[name] or ""] or {} do
			if answer == "yes" then
				add(string.match(key, "^ticket (.+)$"))
			end
		end
	end
	return prs, tickets
end

-- The stacks a chat's pull requests are in, drawn like Linear's: the last to merge first, and what
-- branches off the longest line a step to the right. `rail` has the parts of a row's lines, one
-- column each: "node" for the pull request itself, "through" for a line passing by, and how it
-- goes on below: "down", "long" (past a branch) or "curve" (into the line on its left).
function M.stacks(pane: number): { { { pr: any, rail: { string } } } }
	local stacks, drawn = {}, {}
	for _, pr in M.get(pane) do
		local root, on = around(pr, function() end)
		if drawn[pr.url] or drawn[root.url] or #on[root.url] == 0 then
			continue
		end
		-- Two halves of one stack can overlap until what joins them is known.
		for _, above in on do
			for i = #above, 1, -1 do
				if drawn[above[i].url] then
					table.remove(above, i)
				end
			end
		end
		local rows, columns = {}, 1
		local function length(one): number
			local most = 0
			for _, other in on[one.url] or {} do
				most = math.max(most, length(other))
			end
			return most + 1
		end
		local function walk(one, column: number)
			drawn[one.url] = true
			columns = math.max(columns, column)
			local above = table.clone(on[one.url] or {})
			table.sort(above, function(a, b)
				if (a.state == "closed") ~= (b.state == "closed") then
					return b.state == "closed"
				elseif length(a) ~= length(b) then
					return length(a) > length(b)
				end
				return a.number > b.number
			end)
			for i, other in above do
				local from = #rows + 1
				walk(other, if i == 1 then column else column + 1)
				local last = rows[#rows]
				if i == 1 then
					last.rail[column] = if #above == 1 then "node down" else "node long"
				else
					for n = from, #rows do
						rows[n].rail[column] = "through"
					end
					last.rail[column + 1] = "node curve"
					if i == #above then
						last.rail[column] = "through end"
					end
				end
			end
			local rail = {}
			for n = 1, column - 1 do
				rail[n] = ""
			end
			rail[column] = "node"
			table.insert(rows, { pr = one, rail = rail })
		end
		walk(root, 1)
		for _, row in rows do
			for n = #row.rail + 1, columns do
				row.rail[n] = ""
			end
		end
		table.insert(stacks, rows)
	end
	return stacks
end

function M.files(pane: number): { { path: string?, url: string?, title: string? } }
	local mine = work[tostring(pane)]
	return if mine then mine.files else {}
end

function M.pr_at(url: string): any
	return known[url]
end

-- What else came up in a chat: pull requests and tickets it didn't work on, and Claude's links.
function M.said(pane: number, cwd: string): ({ any }, { { id: string, title: string } }, { { url: string, title: string } })
	local name = tostring(pane)
	local mine = work[name]
	if not mine then
		return {}, {}, {}
	end
	local seen = {}
	local prs, tickets = M.get(pane)
	for _, pr in prs do
		seen[pr.url] = true
	end
	for _, ticket in tickets do
		seen[ticket.id] = true
	end
	prs, tickets = {}, {}
	for _, link in said_links(name, cwd) do
		local pr = found[request(link) :: string]
		if pr and not seen[pr.url] then
			seen[pr.url] = true
			table.insert(prs, pr)
		end
	end
	for _, ticket in mine.said_tickets do
		if #tickets < SAID_MAX and not seen[ticket] and string.find(ticket, "^" .. TEAM .. "%-") then
			table.insert(tickets, { id = ticket, title = titles[ticket] or "" })
		end
	end
	return prs, tickets, mine.links
end

-- What may be the chat's, for you to say, and the branches you said are, until they have a pull
-- request. `key` is what M.judge takes. A number is only here if it is a pull request, and another
-- team's ticket if Linear gave its title: "SHA-256" looks like one.
type Maybe = { key: string, pr: any?, ticket: { id: string, title: string }?, branch: string?, repo: string? }
function M.maybe(pane: number, cwd: string): ({ Maybe }, { Maybe })
	local name = tostring(pane)
	local mine = work[name]
	if not mine then
		return {}, {}
	end
	local answers = judged[sessions[name] or ""] or {}
	local seen = {}
	local prs, tickets = M.get(pane)
	local said_prs, said_tickets = M.said(pane, cwd)
	for _, list in { prs, said_prs } do
		for _, pr in list do
			seen[pr.url] = true
		end
	end
	for _, list in { tickets, said_tickets } do
		for _, ticket in list do
			seen[ticket.id] = true
		end
	end
	local maybe, branches = {}, {}
	local function branch(repo: string, its: string, into)
		if found["branch " .. repo .. " " .. its] == false then
			table.insert(into, { key = "branch " .. repo .. " " .. its, branch = its, repo = repo })
		end
	end
	for _, one in maybe_links(name, cwd) do
		local pr = found[request(one.link) :: string]
		if answers[one.key] then
			continue
		elseif pr and not seen[pr.url] then
			seen[pr.url] = true
			table.insert(maybe, { key = one.key, pr = pr })
		elseif one.link.branch then
			branch(one.link.repo :: string, one.link.branch, maybe)
		end
	end
	for _, ticket in mine.said_tickets do
		local key = "ticket " .. ticket
		if not seen[ticket] and not answers[key] and titles[ticket] then
			table.insert(maybe, { key = key, ticket = { id = ticket, title = titles[ticket] } })
		end
	end
	for key, answer in answers do
		local repo, its = string.match(key, "^branch (%S+) (%S+)$")
		if repo and answer == "yes" then
			branch(repo, its, branches)
		end
	end
	table.sort(branches, function(a, b)
		return a.key < b.key
	end)
	return maybe, branches
end

-- Whether a chat's links are still coming: its file is being read for the first time, or GitHub
-- hasn't answered about some. Not the checks for news after that, which never stop.
function M.loading(pane: number, cwd: string): boolean
	local name = tostring(pane)
	if not work[name] then
		return chats_busy
	elseif not github_busy then
		return false
	end
	local answers = judged[sessions[name] or ""] or {}
	local all = all_links(name)
	table.move(said_links(name, cwd), 1, SAID_MAX, #all + 1, all)
	for _, maybe in maybe_links(name, cwd) do
		if not answers[maybe.key] then
			table.insert(all, maybe.link)
		end
	end
	for _, link in all do
		local key = request(link)
		if key and found[key] == nil then
			return true
		end
	end
	return false
end

-- "yes", "no", or nil to be asked again. Without a key, every "no" is taken back.
function M.judge(pane: number, key: string?, answer: string?)
	local session = sessions[tostring(pane)]
	if not session then
		return
	end
	local answers = judged[session] or {}
	if key then
		answers[key] = answer
	else
		for one, was in answers do
			if was == "no" then
				answers[one] = nil
			end
		end
	end
	judged[session] = if next(answers) then answers else nil
	tern.kv.set("judged", judged)
end

function M.judged(pane: number): ({ [string]: string }, number)
	local answers = judged[sessions[tostring(pane)] or ""] or {}
	local no = 0
	for _, answer in answers do
		no += if answer == "no" then 1 else 0
	end
	return answers, no
end

function M.ticket_url(ticket: string): string
	return LINEAR .. ticket
end

-- What was typed for a link: a URL, a PR number, a ticket, "none", or nothing for automatic.
-- Returns why it can't be used, if it can't.
function M.link(pane: number, cwd: string, text: string): string?
	local key = tostring(pane)
	text = string.match(text, "^%s*(.-)%s*$") or ""
	local repo, number = string.match(text, "github%.com/([%w%-_.]+/[%w%-_.]+)/pull/(%d+)")
	local here = repos[cwd] and repos[cwd].repo
	number = number or string.match(text, "^#?(%d+)$")
	if text == "" then
		set(key, nil)
	elseif string.lower(text) == "none" then
		set(key, { kind = "manual" })
	elseif number then
		if not (repo or here) then
			return "This chat isn't in a GitHub repo, so paste the PR's full link"
		end
		set(key, { kind = "manual", repo = repo or here, pr = tonumber(number) })
	elseif ticket_in(text) then
		set(key, { kind = "manual", repo = here, ticket = ticket_in(text) })
	else
		return "Use a PR link or number, or a ticket like " .. TEAM .. "-1234"
	end
	return nil
end

-- What the prompt starts with.
function M.typed(pane: number): string
	local link = links[tostring(pane)]
	if not link or link.kind ~= "manual" then
		return ""
	end
	return if link.pr then "https://github.com/" .. link.repo .. "/pull/" .. link.pr else link.ticket or "none"
end

return M
