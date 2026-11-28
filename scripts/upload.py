#!/usr/bin/env python3
"""upload.py <out-dir> <project> — send final.mp4 (and an HLS folder if present) to the owner's storage.

Backblaze B2 (S3 API): B2_KEY_ID, B2_APP_KEY, B2_BUCKET, B2_ENDPOINT (e.g. https://s3.us-west-004.backblazeb2.com)
Hugging Face Bucket:   HF_TOKEN (write), HF_BUCKET (e.g. fahadaliraza786/animo-videos or hf://buckets/fahadaliraza786/animo-videos)
Either, both or none can be configured. Prints object keys only, never URLs with credentials.
"""
import json, os, sys, time

out, project = sys.argv[1], sys.argv[2]
stamp = time.strftime("%Y%m%d-%H%M%S")
prefix = f"videos/{project}/{stamp}"
files = []
for root, _, names in os.walk(out):
    for n in names:
        if n == "final.mp4" or root.endswith("hls") or os.path.basename(root) == "hls":
            p = os.path.join(root, n)
            files.append((p, f"{prefix}/{os.path.relpath(p, out)}"))
if not files:
    sys.exit("nothing to upload")
done = {}

if all(os.environ.get(k) for k in ("B2_KEY_ID", "B2_APP_KEY", "B2_BUCKET", "B2_ENDPOINT")):
    import boto3
    s3 = boto3.client("s3", endpoint_url=os.environ["B2_ENDPOINT"],
                      aws_access_key_id=os.environ["B2_KEY_ID"], aws_secret_access_key=os.environ["B2_APP_KEY"])
    for p, key in files:
        ctype = "video/mp4" if p.endswith(".mp4") else ("application/vnd.apple.mpegurl" if p.endswith(".m3u8") else "video/mp2t")
        s3.upload_file(p, os.environ["B2_BUCKET"], key, ExtraArgs={"ContentType": ctype})
    done["b2"] = f"{prefix}/final.mp4"
    print(f"b2: {len(files)} file(s) under {prefix}/")

if os.environ.get("HF_TOKEN") and os.environ.get("HF_BUCKET"):
    from huggingface_hub import batch_bucket_files
    bucket = os.environ["HF_BUCKET"].strip().removeprefix("hf://buckets/").strip("/")
    batch_bucket_files(bucket, add=[(p, key) for p, key in files], token=os.environ["HF_TOKEN"])
    done["hf_bucket"] = f"{prefix}/final.mp4"
    print(f"hf bucket: {len(files)} file(s) under {prefix}/")

if not done:
    print("no storage configured: full video kept only for this run (preview still goes to the private repo)")
rp = os.path.join(out, "report.json")
r = json.load(open(rp)) if os.path.exists(rp) else {}
r["stored"] = done
json.dump(r, open(rp, "w"), indent=1)
