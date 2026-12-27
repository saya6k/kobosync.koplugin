local json = require("dkjson")
local StateStore = dofile("kobosync_statestore.lua")
local SyncEngine = dofile("kobosync_syncengine.lua")

local function new_store()
    local path = os.tmpname()
    os.remove(path)
    return StateStore.new{ path = path, json = json }
end

local function entitlement(uuid, opts)
    opts = opts or {}
    return {
        BookEntitlement = {
            Id = uuid,
            IsRemoved = opts.removed or false,
            RevisionId = opts.revision or uuid,
            LastModified = opts.last_modified or "2026-07-25T00:00:00Z",
        },
        BookMetadata = {
            EntitlementId = uuid,
            Title = opts.title or "Some Title",
            Contributors = opts.contributors or { "Author One" },
            RevisionId = opts.revision or uuid,
            DownloadUrls = opts.download_urls or {
                { Format = "KEPUB", Url = "https://s/dl/" .. uuid .. "/kepub", Size = opts.size or 1000 },
            },
            Series = opts.series,
        },
        ReadingState = opts.reading_state,
    }
end

describe("SyncEngine.process_items", function()
    it("stores new entitlements in the catalog", function()
        local store = new_store()
        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", {
                title = "시리즈 25화", contributors = { "지은이" },
                series = { Name = "시리즈", Number = 25.0, NumberFloat = 25.0 },
            }) },
            { NewEntitlement = entitlement("u2") },
        }, result)
        assert.are.equal(2, result.new)
        local book = store:get_book("u1")
        assert.are.equal("시리즈 25화", book.title)
        assert.are.equal("지은이", book.author)
        assert.are.equal("시리즈", book.series_name)
        assert.are.equal(25.0, book.series_number)
        assert.is_truthy(book.download_urls)
    end)

    it("joins multiple contributors", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", { contributors = { "A", "B" } }) },
        }, SyncEngine.new_result())
        assert.are.equal("A, B", store:get_book("u1").author)
    end)

    it("updates catalog on changed entitlements without wiping local fields", function()
        local store = new_store()
        store:upsert_book("u1", { downloaded = true, local_path = "/b/x.epub" })
        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { ChangedEntitlement = entitlement("u1", { title = "New Title" }) },
        }, result)
        assert.are.equal(1, result.changed)
        local book = store:get_book("u1")
        assert.are.equal("New Title", book.title)
        assert.is_true(book.downloaded)
        assert.are.equal("/b/x.epub", book.local_path)
    end)

    it("queues downloaded removed books for confirmation, drops undownloaded silently", function()
        local store = new_store()
        store:upsert_book("kept", { title = "Kept", downloaded = true, local_path = "/b/kept.epub" })
        store:upsert_book("ghost", { title = "Ghost", downloaded = false })
        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { ChangedEntitlement = entitlement("kept", { removed = true }) },
            { ChangedEntitlement = entitlement("ghost", { removed = true }) },
        }, result)
        assert.are.equal(2, result.removed)
        assert.are.equal(1, #result.delete_candidates)
        assert.are.equal("kept", result.delete_candidates[1].uuid)
        assert.are.equal("/b/kept.epub", result.delete_candidates[1].local_path)
        -- kept stays in catalog until the user confirms; ghost is gone
        assert.is_truthy(store:get_book("kept"))
        assert.is_nil(store:get_book("ghost"))
    end)

    it("applies ChangedReadingState to the catalog", function()
        local store = new_store()
        store:upsert_book("u1", { title = "A" })
        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { ChangedReadingState = { ReadingState = {
                EntitlementId = "u1",
                LastModified = "2026-07-24T03:12:25Z",
                CurrentBookmark = { ProgressPercent = 3.72 },
            } } },
        }, result)
        assert.are.equal(1, result.states)
        assert.are.equal(3.72, store:get_book("u1").server_state.CurrentBookmark.ProgressPercent)
    end)

    it("ignores unknown item types", function()
        local store = new_store()
        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { SomethingFromTheFuture = { Whatever = true } },
        }, result)
        assert.are.equal(0, result.new + result.changed + result.states + result.removed)
    end)
end)

describe("SyncEngine metadata fill-in", function()
    local function state_only(store, uuid)
        SyncEngine.process_items(store, {
            { ChangedReadingState = { ReadingState = {
                EntitlementId = uuid, LastModified = "2026-07-24T03:12:25Z",
            } } },
        }, SyncEngine.new_result())
    end

    it("lists entries the server sent only a reading state for", function()
        local store = new_store()
        SyncEngine.process_items(store, { { NewEntitlement = entitlement("full") } },
            SyncEngine.new_result())
        state_only(store, "stub-b")
        state_only(store, "stub-a")
        store:upsert_book("gone", { metadata_unavailable = true })
        assert.are.same({ "stub-a", "stub-b" }, SyncEngine.books_missing_metadata(store))
    end)

    it("fills an entry from metadata and keeps its reading state", function()
        local store = new_store()
        state_only(store, "u1")
        SyncEngine.apply_metadata(store, "u1", entitlement("u1", {
            title = "Filled", series = { Name = "S", Number = 2 },
        }).BookMetadata)
        local book = store:get_book("u1")
        assert.are.equal("Filled", book.title)
        assert.are.equal("S", book.series_name)
        assert.is_truthy(SyncEngine.pick_download(book.download_urls))
        assert.are.equal("u1", book.server_state.EntitlementId)
        assert.are.same({}, SyncEngine.books_missing_metadata(store))
    end)

    it("does not ask again for a book that has nothing to download", function()
        local store = new_store()
        state_only(store, "u1")
        SyncEngine.apply_metadata(store, "u1", { Title = "No files" })
        assert.are.equal("No files", store:get_book("u1").title)
        assert.are.same({}, SyncEngine.books_missing_metadata(store))
    end)
end)

describe("SyncEngine.plan_downloads with shelves", function()
    local function catalog()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("shelved") },
            { NewEntitlement = entitlement("by-rev", { revision = "rev-1" }) },
            { NewEntitlement = entitlement("loose") },
        }, SyncEngine.new_result())
        store:set_tag("t1", { name = "S", books = { "shelved", "rev-1", "unknown" } })
        return store
    end

    local function uuids(plan)
        local out = {}
        for _idx, item in ipairs(plan) do table.insert(out, item.uuid) end
        table.sort(out)
        return out
    end

    it("fetches shelf books on demand when asked to", function()
        local plan = SyncEngine.plan_downloads(catalog(), "on_demand", { shelves = true })
        assert.are.same({ "by-rev", "shelved" }, uuids(plan))
    end)

    it("leaves shelves alone without the option", function()
        assert.are.same({}, uuids(SyncEngine.plan_downloads(catalog(), "on_demand")))
    end)

    it("does not fetch a shelf book that is already here", function()
        local store = catalog()
        local pick = SyncEngine.pick_download(store:get_book("shelved").download_urls)
        store:upsert_book("shelved", {
            downloaded = true, downloaded_revision = "shelved", downloaded_size = pick.Size,
        })
        local plan = SyncEngine.plan_downloads(store, "on_demand", { shelves = true })
        assert.are.same({ "by-rev" }, uuids(plan))
    end)
end)

-- Shaped like calibre-web's create_kobo_tag: members named by book uuid.
local function tag(id, name, members)
    local items = {}
    for _idx, uuid in ipairs(members or {}) do
        table.insert(items, { RevisionId = uuid, Type = "ProductRevisionTagItem" })
    end
    return { Tag = {
        Id = id, Name = name, Items = items, Type = "UserTag",
        Created = "2026-07-25T00:00:00Z", LastModified = "2026-07-25T00:00:00Z",
    } }
end

describe("SyncEngine.process_items with tags", function()
    it("stores a new shelf with its members", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewTag = tag("t1", "To read", { "u1", "u2" }) },
        }, SyncEngine.new_result())
        assert.are.same({ name = "To read", books = { "u1", "u2" } }, store:tags()["t1"])
    end)

    it("replaces the members on a change rather than merging them", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewTag = tag("t1", "To read", { "u1", "u2" }) },
            { ChangedTag = tag("t1", "Reading", { "u2" }) },
        }, SyncEngine.new_result())
        assert.are.same({ name = "Reading", books = { "u2" } }, store:tags()["t1"])
    end)

    it("drops a deleted shelf", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewTag = tag("t1", "To read", { "u1" }) },
            { DeletedTag = { Tag = { Id = "t1", LastModified = "2026-07-26T00:00:00Z" } } },
        }, SyncEngine.new_result())
        assert.is_nil(store:tags()["t1"])
    end)

    it("keeps an empty shelf and skips one without a name or id", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewTag = tag("t1", "Empty") },
            { NewTag = tag("t2", "") },
            { NewTag = { Tag = { Name = "No id" } } },
            { NewTag = {} },
        }, SyncEngine.new_result())
        assert.are.same({ t1 = { name = "Empty", books = {} } }, store:tags())
    end)

    it("does not count shelves as book changes", function()
        local store = new_store()
        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { NewTag = tag("t1", "To read", { "u1" }) },
        }, result)
        assert.are.equal(0, result.new + result.changed + result.states + result.removed)
    end)
end)

describe("SyncEngine.pick_download", function()
    it("prefers epub over kepub", function()
        local pick = SyncEngine.pick_download({
            { Format = "KEPUB", Url = "u-kepub" },
            { Format = "EPUB3", Url = "u-epub3" },
        })
        assert.are.equal("u-epub3", pick.Url)
    end)

    it("falls back to kepub when that is all the server offers", function()
        local pick = SyncEngine.pick_download({
            { Format = "KEPUB", Url = "u-kepub", Size = 44793 },
        })
        assert.are.equal("KEPUB", pick.Format)
    end)

    it("returns nil for missing or unusable urls", function()
        assert.is_nil(SyncEngine.pick_download(nil))
        assert.is_nil(SyncEngine.pick_download({}))
        assert.is_nil(SyncEngine.pick_download({ { Format = "PDF", Url = "u" } }))
    end)
end)

describe("SyncEngine filenames", function()
    it("builds sanitized names and keeps unicode", function()
        assert.are.equal("제목_ 부제 - 지은이",
            SyncEngine.sanitize_filename('제목: 부제', "지은이"))
        assert.are.equal("a_b_c_d", SyncEngine.sanitize_filename("a/b\\c*d", nil))
        assert.are.equal("Untitled", SyncEngine.sanitize_filename(nil, nil))
        assert.are.equal("_hidden", SyncEngine.sanitize_filename(".hidden", nil))
    end)

    it("truncates long titles at utf8 boundaries", function()
        local long = string.rep("가", 100) -- 300 bytes
        local name = SyncEngine.sanitize_filename(long, nil)
        assert.is_true(#name <= 120)
        assert.are.equal(0, #name % 3) -- no split hangul sequence
    end)

    it("maps kepub format to the kepub.epub extension", function()
        assert.are.equal(".kepub.epub", SyncEngine.extension_for("KEPUB"))
        assert.are.equal(".epub", SyncEngine.extension_for("EPUB3"))
    end)

    it("resolves collisions with a uuid suffix", function()
        local taken = { ["A.epub"] = true }
        local name = SyncEngine.unique_filename("A", ".epub", "12345678-x", function(n) return taken[n] end)
        assert.are.equal("A [12345678].epub", name)
        assert.are.equal("B.epub",
            SyncEngine.unique_filename("B", ".epub", "12345678-x", function(n) return taken[n] end))
    end)
end)

describe("SyncEngine.plan_downloads", function()
    local function seed(store)
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", { title = "A" }) },
            { NewEntitlement = entitlement("u2", { title = "B" }) },
        }, SyncEngine.new_result())
    end

    it("auto mode downloads everything not yet downloaded", function()
        local store = new_store()
        seed(store)
        local plan = SyncEngine.plan_downloads(store, "auto")
        assert.are.equal(2, #plan)
        assert.are.equal("A", plan[1].title)
        assert.are.equal("KEPUB", plan[1].format)
    end)

    it("on_demand mode downloads nothing new", function()
        local store = new_store()
        seed(store)
        assert.are.equal(0, #SyncEngine.plan_downloads(store, "on_demand"))
    end)

    it("re-downloads a downloaded book when the file size changed (calibre-web keeps RevisionId constant)", function()
        local store = new_store()
        seed(store)
        store:upsert_book("u1", { downloaded = true, downloaded_revision = "u1", downloaded_size = 1000 })
        -- same revision, changed size -> stale
        SyncEngine.process_items(store, {
            { ChangedEntitlement = entitlement("u1", { size = 2222 }) },
        }, SyncEngine.new_result())
        local plan = SyncEngine.plan_downloads(store, "on_demand")
        assert.are.equal(1, #plan)
        assert.are.equal("u1", plan[1].uuid)
        assert.is_true(plan[1].redownload)
    end)

    it("does not re-download when nothing changed", function()
        local store = new_store()
        seed(store)
        store:upsert_book("u1", { downloaded = true, downloaded_revision = "u1", downloaded_size = 1000 })
        store:upsert_book("u2", { downloaded = true, downloaded_revision = "u2", downloaded_size = 1000 })
        assert.are.equal(0, #SyncEngine.plan_downloads(store, "auto"))
    end)
end)

describe("SyncEngine.short_title", function()
    it("drops a repeated series prefix, as calibre-web sends it for chapters", function()
        assert.are.equal("Chapter 25",
            SyncEngine.short_title("S - S Chapter 25", "S"))
    end)

    it("drops a single series prefix", function()
        assert.are.equal("Chapter 3", SyncEngine.short_title("S - Chapter 3", "S"))
    end)

    it("handles en dash and colon separators", function()
        assert.are.equal("3", SyncEngine.short_title("S – 3", "S"))
        assert.are.equal("3", SyncEngine.short_title("S: 3", "S"))
    end)

    it("strips a multi-byte prefix without splitting characters", function()
        assert.are.equal("3", SyncEngine.short_title("가나 - 3", "가나"))
        -- "가" and "가나" share a leading byte; the shorter name must not match.
        assert.are.equal("가나 - 3", SyncEngine.short_title("가나 - 3", "다라"))
    end)

    it("keeps the title when stripping would leave nothing", function()
        assert.are.equal("S", SyncEngine.short_title("S", "S"))
        assert.are.equal("S -", SyncEngine.short_title("S -", "S"))
    end)

    it("only strips at a separator or space, never mid-word", function()
        assert.are.equal("Some Book", SyncEngine.short_title("Some Book", "S"))
        assert.are.equal("가나다 이야기", SyncEngine.short_title("가나다 이야기", "가나"))
    end)

    it("leaves unrelated titles and missing series alone", function()
        assert.are.equal("Some Book", SyncEngine.short_title("Some Book", nil))
        assert.are.equal("Some Book", SyncEngine.short_title("Some Book", ""))
    end)
end)

describe("SyncEngine.group_by_series", function()
    local function book(uuid, opts)
        opts = opts or {}
        return {
            uuid = uuid,
            title = opts.title or uuid,
            series_name = opts.series,
            series_number = opts.number,
            downloaded = opts.downloaded,
        }
    end

    it("groups by series and orders chapters by number, not by title", function()
        local groups, standalone = SyncEngine.group_by_series{
            book("c10", { series = "S", number = 10, title = "10화" }),
            book("c2", { series = "S", number = 2, title = "2화" }),
            book("c1", { series = "S", number = 1, title = "1화" }),
        }
        assert.are.equal(0, #standalone)
        assert.are.equal(1, #groups)
        assert.are.equal("S", groups[1].name)
        assert.are.same({ "c1", "c2", "c10" },
            { groups[1].books[1].uuid, groups[1].books[2].uuid, groups[1].books[3].uuid })
    end)

    it("sorts numeric strings as numbers", function()
        local groups = SyncEngine.group_by_series{
            book("c10", { series = "S", number = "10" }),
            book("c2", { series = "S", number = "2" }),
        }
        assert.are.equal("c2", groups[1].books[1].uuid)
    end)

    it("puts chapters without a number last, ordered by title", function()
        local groups = SyncEngine.group_by_series{
            book("z", { series = "S", title = "Zebra" }),
            book("a", { series = "S", title = "Apple" }),
            book("n", { series = "S", number = 1 }),
        }
        assert.are.same({ "n", "a", "z" },
            { groups[1].books[1].uuid, groups[1].books[2].uuid, groups[1].books[3].uuid })
    end)

    it("counts downloaded chapters per series", function()
        local groups = SyncEngine.group_by_series{
            book("c1", { series = "S", number = 1, downloaded = true }),
            book("c2", { series = "S", number = 2 }),
        }
        assert.are.equal(1, groups[1].downloaded)
        assert.are.equal(2, #groups[1].books)
    end)

    it("separates books with no series and sorts both lists by name", function()
        local groups, standalone = SyncEngine.group_by_series{
            book("b", { title = "Beta" }),
            book("a", { title = "Alpha" }),
            book("s2", { series = "Second", number = 1 }),
            book("s1", { series = "First", number = 1 }),
        }
        assert.are.same({ "First", "Second" }, { groups[1].name, groups[2].name })
        assert.are.same({ "Alpha", "Beta" }, { standalone[1].title, standalone[2].title })
    end)

    it("treats an empty series name as no series", function()
        local groups, standalone = SyncEngine.group_by_series{ book("a", { series = "" }) }
        assert.are.equal(0, #groups)
        assert.are.equal(1, #standalone)
    end)
end)

describe("SyncEngine.filter_books", function()
    local books = {
        { uuid = "a", title = "Alpha", series_name = "First" },
        { uuid = "b", title = "Beta", series_name = "Second", downloaded = true },
        { uuid = "c", title = "가나다" },
    }

    local function uuids(list)
        local out = {}
        for _, b in ipairs(list) do table.insert(out, b.uuid) end
        return out
    end

    it("returns everything when no filter is set", function()
        assert.are.same({ "a", "b", "c" }, uuids(SyncEngine.filter_books(books)))
        assert.are.same({ "a", "b", "c" }, uuids(SyncEngine.filter_books(books, { query = "" })))
    end)

    it("matches the title case-insensitively", function()
        assert.are.same({ "a" }, uuids(SyncEngine.filter_books(books, { query = "alp" })))
        assert.are.same({ "a" }, uuids(SyncEngine.filter_books(books, { query = "ALP" })))
    end)

    it("matches the series name", function()
        assert.are.same({ "b" }, uuids(SyncEngine.filter_books(books, { query = "second" })))
    end)

    it("matches multi-byte titles literally", function()
        assert.are.same({ "c" }, uuids(SyncEngine.filter_books(books, { query = "가나" })))
    end)

    it("treats the query as plain text, not a Lua pattern", function()
        local patterned = { { uuid = "p", title = "a.c" }, { uuid = "q", title = "abc" } }
        assert.are.same({ "p" }, uuids(SyncEngine.filter_books(patterned, { query = "a.c" })))
    end)

    it("keeps only downloaded books when asked", function()
        assert.are.same({ "b" }, uuids(SyncEngine.filter_books(books, { downloaded_only = true })))
    end)

    it("combines query and downloaded filter", function()
        assert.are.same({}, uuids(SyncEngine.filter_books(books, {
            query = "alpha", downloaded_only = true,
        })))
    end)
end)

describe("SyncEngine.collapse_series_title", function()
    it("keeps one copy of a repeated series name, for use in filenames", function()
        assert.are.equal("S Chapter 25",
            SyncEngine.collapse_series_title("S - S Chapter 25", "S"))
    end)

    it("leaves a title that does not repeat the series", function()
        assert.are.equal("Some Book", SyncEngine.collapse_series_title("Some Book", "S"))
        assert.are.equal("Some Book", SyncEngine.collapse_series_title("Some Book", nil))
    end)

    it("is idempotent on an already collapsed title", function()
        local once = SyncEngine.collapse_series_title("S - S Chapter 25", "S")
        assert.are.equal(once, SyncEngine.collapse_series_title(once, "S"))
    end)
end)

describe("SyncEngine.reconcile_downloads", function()
    local function store_with(books)
        local store = new_store()
        for uuid, fields in pairs(books) do
            store:upsert_book(uuid, fields)
        end
        return store
    end

    it("clears the flag when the local file is gone", function()
        local store = store_with{
            gone = { downloaded = true, local_path = "/b/gone.epub" },
            kept = { downloaded = true, local_path = "/b/kept.epub" },
        }
        local reset = SyncEngine.reconcile_downloads(store, function(path)
            return path == "/b/kept.epub"
        end)
        assert.are.equal(1, reset)
        assert.is_false(store:get_book("gone").downloaded)
        assert.is_true(store:get_book("kept").downloaded)
    end)

    it("clears the flag when local_path was never recorded", function()
        local store = store_with{ odd = { downloaded = true } }
        assert.are.equal(1, SyncEngine.reconcile_downloads(store, function() return true end))
        assert.is_false(store:get_book("odd").downloaded)
    end)

    it("never probes books that are not marked downloaded", function()
        local store = store_with{ a = { downloaded = false }, b = {} }
        local probed = 0
        local reset = SyncEngine.reconcile_downloads(store, function()
            probed = probed + 1
            return false
        end)
        assert.are.equal(0, reset)
        assert.are.equal(0, probed)
    end)

    it("makes a locally deleted book eligible for download again", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", { title = "A" }) },
        }, SyncEngine.new_result())
        store:upsert_book("u1", {
            downloaded = true, local_path = "/b/a.epub",
            downloaded_revision = "u1", downloaded_size = 1000,
        })
        assert.are.equal(0, #SyncEngine.plan_downloads(store, "auto"))
        SyncEngine.reconcile_downloads(store, function() return false end)
        local plan = SyncEngine.plan_downloads(store, "auto")
        assert.are.equal(1, #plan)
        assert.are.equal("u1", plan[1].uuid)
    end)
end)

describe("SyncEngine cover urls", function()
    it("reads the template out of the Resources object", function()
        assert.are.equal("https://s/{ImageId}/{Width}/{Height}/false/image.jpg",
            SyncEngine.image_url_template({ Resources = {
                image_url_template = "https://s/{ImageId}/{Width}/{Height}/false/image.jpg",
            } }))
    end)

    it("returns nil when the response carries no template", function()
        assert.is_nil(SyncEngine.image_url_template(nil))
        assert.is_nil(SyncEngine.image_url_template({}))
        assert.is_nil(SyncEngine.image_url_template({ Resources = {} }))
        assert.is_nil(SyncEngine.image_url_template({ Resources = { image_url_template = "" } }))
    end)

    it("builds a fallback template from the sync prefix", function()
        assert.are.equal("https://s/kobo/tok/{ImageId}/{Width}/{Height}/false/image.jpg",
            SyncEngine.default_image_url_template("https://s/kobo/tok/"))
        assert.is_nil(SyncEngine.default_image_url_template(nil))
    end)

    it("fills id and size into the template", function()
        local t = "https://s/{ImageId}/{Width}/{Height}/false/image.jpg"
        assert.are.equal("https://s/abc/300/450/false/image.jpg",
            SyncEngine.cover_url(t, "abc", 300, 450))
    end)

    it("does not read a percent in the id as a capture reference", function()
        local t = "https://s/{ImageId}/x.jpg"
        assert.are.equal("https://s/a%1b/x.jpg", SyncEngine.cover_url(t, "a%1b"))
    end)

    it("returns nil without a template or an id", function()
        assert.is_nil(SyncEngine.cover_url(nil, "abc", 1, 1))
        assert.is_nil(SyncEngine.cover_url("https://s/{ImageId}", nil, 1, 1))
        assert.is_nil(SyncEngine.cover_url("https://s/{ImageId}", "", 1, 1))
    end)
end)

describe("SyncEngine.extra_metadata", function()
    it("flattens the publisher and keeps the entitlement timestamps", function()
        local meta = SyncEngine.extra_metadata(
            { Publisher = { Name = "P", Imprint = "I" }, Language = "ko" },
            { Created = "2026-07-24T02:08:33Z", Status = "Active" })
        assert.are.equal("P", meta.publisher)
        assert.are.equal("I", meta.imprint)
        assert.are.equal("ko", meta.language)
        assert.are.equal("2026-07-24T02:08:33Z", meta.created)
        assert.are.equal("Active", meta.status)
    end)

    it("drops empty strings so they do not pad the catalog", function()
        local meta = SyncEngine.extra_metadata({ Subtitle = "", Language = "ko" }, {})
        assert.is_nil(meta.subtitle)
        assert.are.equal("ko", meta.language)
    end)

    it("keeps false flags, which are meaningful", function()
        local meta = SyncEngine.extra_metadata({}, { IsLocked = false })
        assert.is_false(meta.is_locked)
    end)

    it("returns nil when there is nothing to keep", function()
        assert.is_nil(SyncEngine.extra_metadata({}, {}))
        assert.is_nil(SyncEngine.extra_metadata(nil, nil))
    end)

    it("falls back to the entitlement's cross revision id", function()
        assert.are.equal("x", SyncEngine.extra_metadata({}, { CrossRevisionId = "x" }).cross_revision_id)
    end)
end)

describe("SyncEngine.process_items metadata capture", function()
    it("stores the cover id, series id and the metadata sub-table", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = {
                BookEntitlement = { Id = "u1", RevisionId = "r1", Created = "2026-07-24T00:00:00Z" },
                BookMetadata = {
                    EntitlementId = "u1",
                    Title = "T",
                    CoverImageId = "cover-1",
                    Series = { Name = "S", Number = 3, Id = "series-1" },
                    Language = "ko",
                },
            } },
        }, SyncEngine.new_result())
        local book = store:get_book("u1")
        assert.are.equal("cover-1", book.cover_id)
        assert.are.equal("series-1", book.series_id)
        assert.are.equal("ko", book.metadata.language)
        assert.are.equal("2026-07-24T00:00:00Z", book.metadata.created)
    end)
end)

describe("SyncEngine.plan_books", function()
    local function book(uuid, opts)
        opts = opts or {}
        return {
            uuid = uuid,
            title = opts.title or uuid,
            revision_id = opts.revision or uuid,
            downloaded = opts.downloaded,
            downloaded_revision = opts.downloaded_revision,
            downloaded_size = opts.downloaded_size,
            download_urls = opts.urls or {
                { Format = "KEPUB", Url = "https://s/" .. uuid, Size = opts.size or 1000 },
            },
        }
    end

    local function uuids(plan)
        local out = {}
        for _idx, item in ipairs(plan) do table.insert(out, item.uuid) end
        return out
    end

    it("plans everything not on the device, whatever the download mode says", function()
        -- plan_downloads would skip these in on_demand mode; asking by hand is
        -- the decision that mode would otherwise make.
        assert.are.same({ "a", "b" }, uuids(SyncEngine.plan_books{ book("a"), book("b") }))
    end)

    it("keeps the order it was given, so chapters arrive in reading order", function()
        assert.are.same({ "c3", "c1", "c2" },
            uuids(SyncEngine.plan_books{ book("c3"), book("c1"), book("c2") }))
    end)

    it("skips a book already on the device", function()
        local downloaded = book("a", { downloaded = true, downloaded_revision = "a", downloaded_size = 1000 })
        assert.are.equal(0, #SyncEngine.plan_books{ downloaded })
    end)

    it("re-plans a downloaded book whose file the server replaced", function()
        local stale = book("a", { downloaded = true, downloaded_revision = "a", downloaded_size = 999 })
        local plan = SyncEngine.plan_books{ stale }
        assert.are.equal(1, #plan)
        assert.is_true(plan[1].redownload)
    end)

    it("skips a book with no downloadable format", function()
        assert.are.equal(0, #SyncEngine.plan_books{
            book("a", { urls = { { Format = "PDF", Url = "u" } } }),
        })
    end)

    it("adds up what the plan will pull down", function()
        local plan = SyncEngine.plan_books{ book("a", { size = 100 }), book("b", { size = 250 }) }
        assert.are.equal(350, SyncEngine.plan_size(plan))
        assert.are.equal(0, SyncEngine.plan_size({}))
    end)
end)

describe("SyncEngine change counting", function()
    it("counts a re-sent entry with only a new timestamp as touched", function()
        -- calibre-web bumps one book per sync request, so this used to report
        -- "Changed: 1" on every run with nothing actually different.
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", { title = "A" }) },
        }, SyncEngine.new_result())

        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { ChangedEntitlement = entitlement("u1", {
                title = "A", last_modified = "2026-07-27T18:01:23Z",
            }) },
        }, result)
        assert.are.equal(0, result.changed)
        assert.are.equal(1, result.touched)
    end)

    it("still counts a real change", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", { title = "A" }) },
        }, SyncEngine.new_result())

        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { ChangedEntitlement = entitlement("u1", { title = "A different title" }) },
        }, result)
        assert.are.equal(1, result.changed)
        assert.are.equal(0, result.touched)
    end)

    it("counts a changed download size, which decides a re-download", function()
        local store = new_store()
        SyncEngine.process_items(store, {
            { NewEntitlement = entitlement("u1", { size = 1000 }) },
        }, SyncEngine.new_result())

        local result = SyncEngine.new_result()
        SyncEngine.process_items(store, {
            { ChangedEntitlement = entitlement("u1", { size = 2222 }) },
        }, result)
        assert.are.equal(1, result.changed)
    end)

    it("counts a book it has never seen as new, not touched", function()
        local result = SyncEngine.new_result()
        SyncEngine.process_items(new_store(), {
            { NewEntitlement = entitlement("u1") },
        }, result)
        assert.are.equal(1, result.new)
        assert.are.equal(0, result.touched)
    end)
end)
