-- Mirrors server shelves (Kobo "tags") into KOReader collections. Pure logic:
-- KOReader's ReadCollection is passed in, along with a realpath function, so
-- this module has no KOReader dependencies of its own.
--
-- A collection holds the downloaded members of its shelf. Books the user put
-- in it by hand are never removed: only files this module added earlier, as
-- recorded in the applied state the caller keeps between runs, are taken out
-- again.

local Collections = {}

-- Catalog books by uuid and by revision id. calibre-web names shelf members by
-- the book uuid, which is the catalog key; a server that sends a real revision
-- id still resolves through the second index.
local function index_books(books)
    local by_uuid, by_revision = {}, {}
    for _idx, book in ipairs(books) do
        by_uuid[book.uuid] = book
        if book.revision_id then
            by_revision[book.revision_id] = book
        end
    end
    return by_uuid, by_revision
end

-- What each shelf should hold on this device: { [tag_id] = { name, files } },
-- files being a set of real paths. ReadCollection keys its entries by real
-- path, so comparing anything else would miss through a symlinked folder.
function Collections.desired(store, realpath)
    local by_uuid, by_revision = index_books(store:list_books())
    local desired = {}
    for id, tag in pairs(store:tags()) do
        local files = {}
        for _idx, member in ipairs(tag.books or {}) do
            local book = by_uuid[member] or by_revision[member]
            local path = book and book.downloaded and book.local_path
            path = path and realpath(path)
            if path then
                files[path] = true
            end
        end
        desired[id] = { name = tag.name, files = files }
    end
    return desired
end

local function as_sorted_list(set)
    local list = {}
    for value in pairs(set) do
        table.insert(list, value)
    end
    table.sort(list)
    return list
end

-- Brings rc in line with `desired`, given what the previous run applied.
-- Writes the collection file only when something changed, and returns the new
-- applied state for the caller to store.
--
-- Shelves are merged by name first: two of them may share one, and then share
-- a collection, so a book stays in it for as long as either shelf holds it.
--
-- A shelf with nothing downloaded gets no collection: on demand, most shelves
-- would otherwise show up as empty collections. It appears with the first
-- book downloaded from it.
function Collections.apply(rc, desired, applied)
    applied = applied or {}
    local changed = {}
    local wanted = {}
    for _id, want in pairs(desired) do
        wanted[want.name] = wanted[want.name] or {}
        for file in pairs(want.files) do
            wanted[want.name][file] = true
        end
    end
    -- By collection name: the files this module put there, and whether it
    -- created the collection. A collection the user has deleted since holds
    -- neither any more.
    local owned, created = {}, {}
    for _id, prev in pairs(applied) do
        if rc.coll[prev.name] then
            owned[prev.name] = owned[prev.name] or {}
            for _idx, file in ipairs(prev.files or {}) do
                owned[prev.name][file] = true
            end
            created[prev.name] = created[prev.name] or prev.created
        end
    end
    -- Renamed on the server: carry the collection over when it is ours, no
    -- other shelf uses it and the new name is free. Otherwise the old one is
    -- left as the user has it, minus what this module put there.
    for id, prev in pairs(applied) do
        local old, new = prev.name, desired[id] and desired[id].name
        if new and new ~= old and created[old] and not wanted[old] and not rc.coll[new] then
            rc:renameCollection(old, new)
            owned[new], owned[old] = owned[old], nil
            created[new], created[old] = true, nil
            changed[old], changed[new] = true, true
        end
    end
    for name, files in pairs(owned) do
        local want = wanted[name] or {}
        for _idx, file in ipairs(as_sorted_list(files)) do
            if not want[file] then
                if rc.coll[name][file] then
                    rc:removeItem(file, name, true)
                    changed[name] = true
                end
                files[file] = nil
            end
        end
        -- Only one this module created, so a collection the user made, or the
        -- default favorites, always stays.
        if created[name] and next(rc.coll[name]) == nil and next(want) == nil then
            rc:removeCollection(name)
            created[name] = nil
            changed[name] = true
        end
    end
    for name, files in pairs(wanted) do
        if not rc.coll[name] and next(files) ~= nil then
            rc:addCollection(name)
            created[name] = true
            changed[name] = true
        end
        for file in pairs(files) do
            if not rc.coll[name][file] then
                rc:addItem(file, name)
                owned[name] = owned[name] or {}
                owned[name][file] = true
                changed[name] = true
            end
        end
    end
    if next(changed) ~= nil then
        rc:write(changed)
    end
    local next_applied = {}
    for id, want in pairs(desired) do
        if rc.coll[want.name] then
            -- Not every file of the shelf: one the user had put there before
            -- is theirs, and stays when it leaves the shelf.
            local files = {}
            for file in pairs(want.files) do
                if owned[want.name] and owned[want.name][file] then
                    files[file] = true
                end
            end
            next_applied[id] = {
                name = want.name,
                created = created[want.name] or false,
                files = as_sorted_list(files),
            }
        end
    end
    return next_applied
end

return Collections
