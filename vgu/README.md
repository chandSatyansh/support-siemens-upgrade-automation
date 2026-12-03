# Hystax Bitmap Manager

This service exposes access to QEMU bitmap APIs to facilitate incremental replications.

- The service can run locally (inside the hypervisor) or remotely (connects to the hypervisor over network using SSH and NBD protocols).
- The service is written in Python 3 and depends only on Python packages available in Debian and RHEL 9+ repositories.
- API access is protected by a user-defined token.

## Deployment

1. Choose a deployment strategy (local or remote) and read the corresponding configuration sample:
    - `docker-compose-local-sample.yaml` for a local hypervisor
    - `docker-compose-remote-sample.yaml` for a remote hypervisor
2. Copy the chosen configuration sample as `docker-compose.yaml` and adapt it to your environment.
3. Install Docker and Docker Compose.
4. Run the service using Docker Compose.
    - Use `docker compose up --build` to run in the foreground.
    - Use `docker compose up --build --detach` to run in the background and `docker compose down` to stop.


## How it works

```
+----------+   LibVirt API   +----------+    QEMU QMP     +----------+
| Bitmap   |---------------->| LibVirt  |---------------->| QEMU     |
| Manager  |    Commands     | Daemon   |    Commands     | Instance |
+----------+                 +----------+                 +----------+
     |                                                         | Starts
     |                                                         v
     |                  NBD protocol                      +-----------+
     +--------------------------------------------------->| QEMU NBD  |
                      Reads bitmap data                   | Server    |
                                                          +-----------+ 
```

1. Bitmap Manager sends bitmap-related commands to LibVirt daemon through local UNIX socket or SSH.
2. LibVirt daemon forwards commands to the QEMU process of the chosen VM (domain).
3. When bitmap read is requested:
    1. An NBD server is started on a local UNIX socket or a network socket in QEMU process. 
    2. Bitmap Manager reads bitmap data over NBD protocol.
    3. The NBD server is stopped.

## Required permissions

### User

Bitmap Manager requires a user with LibVirt access: usually such user can launch `virsh` to run some commands on the hypervisor node.

Depending on your chosen deployment strategy (local or remote), Bitmap Manager either runs under that user, or connects as that user over SSH.

The user must be allowed to execute LibVirt APIs described below.

### Required LibVirt APIs

Bitmap Manager uses the following LibVirt APIs:

- `virConnectOpenAuth`
- `virConnectSetKeepAlive`
- `virDomainLookupByUUID`
- `virDomainGetUUIDString`
- `virDomainGetXMLDesc`
- `virDomainQemuMonitorCommand`

The corresponding LibVirt permissions are:

- connect: getattr
- domain: getattr, read, write

The `virDomainQemuMonitorCommand` LibVirt API call is used to run the following QEMU Machine Protocol APIs:

- `query-block`
- `block-dirty-bitmap-add`
- `block-dirty-bitmap-remove`
- `block-dirty-bitmap-clear`
- `block-dirty-bitmap-disable`
- `block-dirty-bitmap-enable`
- `block-dirty-bitmap-merge`
- `nbd-server-start`
- `nbd-server-stop`
- `block-export-add`
- `block-export-del`
- `object-add` (if TLS PSK is used for QEMU NBD)
- `object-del` (if TLS PSK is used for QEMU NBD)

### Required network settings

#### Local deployments

- Replication Agent must have access to Bitmap Manager API port (default 8818) on hypervisor node.

#### Remote deployments

- Replication Agent must have access to Bitmap Manager API port (default 8818) on the machine Bitmap Manager is deployed on.
- Bitmap Manager must have SSH access to LibVirt user on hypervisor node.
- Bitmap Manager must have NBD access to a user-configured range of QEMU NBD ports on hypervisor node.
    - Setting up TLS PSK for QEMU NBD is recommended, otherwise NBD access is unauthenticated.

## Development

1. Install Docker and Docker Compose.
2. Copy `docker-compose-remote-sample.yaml` or `docker-compose-local-sample.yaml` as `docker-compose.yaml` and adapt it to your environment.
3. Use the following commands:
    - Run `make build` to build the Docker image
    - Run `make run` to build and run the service
    - Run `make test` to run unit and functional tests
    - Run `source venv.sh` from any other Acura repo, then go to `bitmap_manager_client` directory and run `python3 upload.py` to upload the client package to development PyPI.

You can also run and debug the service locally (without Docker) in your IDE if you install the packages listed in `Dockerfile`.

## Implemented API endpoints:

- Check service health
    - `GET /bitmap_manager/v1/health`
- List disks
    - `GET /bitmap_manager/v1/domains/{domain_uuid}/disks`
- Get disk
    - `GET /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}`
- List bitmaps
    - `GET /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}/bitmaps`
- Create bitmap
    - `POST /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}/bitmaps`
- Get bitmap
    - `GET /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}/bitmaps/{bitmap_name}`
- Delete bitmap
    - `DELETE /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}/bitmaps/{bitmap_name}`
- Bitmap action (clear, disable, enable, merge)
    - `PATCH /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}/bitmaps/{bitmap_name}`
- Get allocation
    - `GET /bitmap_manager/v1/domains/{domain_uuid}/disks/{disk_name}/allocation?bitmap={bitmap_name}&force=false`
        - Omit `bitmap` argument to read disk allocation
        - Set `force` argument to `true` to forcibly restart NBD server if necessary
