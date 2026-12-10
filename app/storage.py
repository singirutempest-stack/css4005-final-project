"""Object storage for attachments: local directory, Amazon S3 or Google Cloud Storage.

Credentials are never read here: boto3 and google-cloud-storage use their
default chains (instance role / service account / env), which is what the
project requires. boto3 also honours AWS_ENDPOINT_URL (moto, MinIO...).
"""

from pathlib import Path


class LocalStorage:
    def __init__(self, directory: str):
        self.root = Path(directory)
        self.root.mkdir(parents=True, exist_ok=True)

    def put(self, key: str, data: bytes, content_type: str) -> None:
        path = self.root / key
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def get(self, key: str) -> bytes:
        return (self.root / key).read_bytes()

    def check(self) -> bool:
        return self.root.is_dir()


class S3Storage:
    def __init__(self, bucket: str):
        import boto3

        self.bucket = bucket
        self.client = boto3.client("s3")

    def put(self, key: str, data: bytes, content_type: str) -> None:
        self.client.put_object(Bucket=self.bucket, Key=key, Body=data, ContentType=content_type)

    def get(self, key: str) -> bytes:
        return self.client.get_object(Bucket=self.bucket, Key=key)["Body"].read()

    def signed_url(self, key: str, ttl: int, filename: str | None = None) -> str:
        params = {"Bucket": self.bucket, "Key": key}
        if filename:
            params["ResponseContentDisposition"] = f'attachment; filename="{filename}"'
        return self.client.generate_presigned_url("get_object", Params=params, ExpiresIn=ttl)

    def check(self) -> bool:
        try:
            self.client.head_bucket(Bucket=self.bucket)
            return True
        except Exception:
            return False


class GCSStorage:
    def __init__(self, bucket: str):
        from google.cloud import storage

        self.bucket = storage.Client().bucket(bucket)

    def signed_url(self, key: str, ttl: int, filename: str | None = None) -> str:
        """V4 signed URL. On a VM there is no private key, so signing goes through
        the IAM signBlob API with the node service account (needs
        roles/iam.serviceAccountTokenCreator on itself)."""
        from datetime import timedelta

        import google.auth
        import google.auth.transport.requests

        creds, _ = google.auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"])
        creds.refresh(google.auth.transport.requests.Request())
        kwargs = {}
        if getattr(creds, "service_account_email", None):
            kwargs = {"service_account_email": creds.service_account_email, "access_token": creds.token}
        disposition = f'attachment; filename="{filename}"' if filename else None
        return self.bucket.blob(key).generate_signed_url(
            version="v4",
            expiration=timedelta(seconds=ttl),
            method="GET",
            response_disposition=disposition,
            **kwargs,
        )

    def put(self, key: str, data: bytes, content_type: str) -> None:
        self.bucket.blob(key).upload_from_string(data, content_type=content_type)

    def get(self, key: str) -> bytes:
        return self.bucket.blob(key).download_as_bytes()

    def check(self) -> bool:
        try:
            return self.bucket.exists()
        except Exception:
            return False


def make_storage(backend: str, bucket: str):
    return {"local": LocalStorage, "s3": S3Storage, "gcs": GCSStorage}[backend](bucket)
