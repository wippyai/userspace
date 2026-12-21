local http = require("http")
local store = require("store")

local RECORDS = "app:fake_s3_store"

-- Stands in for S3, path-style, behind the upload tests' storage entry. The
-- object name says what storage holds: "stored-<bytes>.<ext>" is an object of
-- that many bytes, "denied-..." is refused (the answer S3 gives a caller
-- without s3:ListBucket for a key that does not exist), any other name is not
-- there.

local function head()
    local req = http.request()
    local res = http.response()
    if not req or not res then
        return
    end

    local name = req:param("name") or ""
    if name:match("^denied%-") then
        res:set_status(http.STATUS.FORBIDDEN)
        return
    end

    local bytes = name:match("^stored%-(%d+)%.")
    if not bytes then
        res:set_status(http.STATUS.NOT_FOUND)
        return
    end

    res:set_header("Content-Length", bytes)
    res:set_header("ETag", '"fake-etag"')
    res:set_status(http.STATUS.OK)
end

-- DeleteObjects: remembers each key it was asked to delete, so a test can see
-- rejected bytes go.
local function delete_objects()
    local req = http.request()
    local res = http.response()
    if not req or not res then
        return
    end

    local body = req:body() or ""
    local records = store.get(RECORDS)
    if records then
        for key in tostring(body):gmatch("<Key>(.-)</Key>") do
            records:set("deleted:" .. key, true)
        end
        records:release()
    end

    res:set_content_type("application/xml")
    res:set_status(http.STATUS.OK)
    res:write('<?xml version="1.0" encoding="UTF-8"?>'
        .. '<DeleteResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"></DeleteResult>')
end

-- CompleteMultipartUpload: accepts whatever parts it is given.
local function complete_multipart()
    local req = http.request()
    local res = http.response()
    if not req or not res then
        return
    end

    local key = (req:param("user") or "") .. "/" .. (req:param("id") or "") .. "/" .. (req:param("name") or "")
    res:set_content_type("application/xml")
    res:set_status(http.STATUS.OK)
    res:write('<?xml version="1.0" encoding="UTF-8"?>'
        .. '<CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
        .. '<Bucket>uploads-test</Bucket><Key>' .. key .. '</Key><ETag>"fake-etag"</ETag>'
        .. '</CompleteMultipartUploadResult>')
end

return {
    head = head,
    delete_objects = delete_objects,
    complete_multipart = complete_multipart,
}
