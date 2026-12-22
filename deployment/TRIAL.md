# Try Hive on one machine

`hive.sh trial up` sets up an Ops server, an Agent server and a first agent on one Linux machine.

It takes a few minutes, most of it downloading.

**Read this first**

- It is for looking around only. Both servers share the machine, so nothing isolates them. A real
  installation uses [separate machines](QUICKSTART.md).
- It cannot be upgraded, restored or joined to a real server. Remove it and start fresh instead.
- You reach it through Tailscale. Anyone your Tailscale policy lets reach the machine can open the
  sign-in page.
- Agents run on the Ops server's own name here, which every real installation refuses.
- The machine's name appears in public certificate logs.
- The certificate lasts 90 days and is not renewed.

## What you need

- Ubuntu 22.04 or 24.04, or Debian 12 or 13, without Hive on it. 8 GB of memory, 20 GB of free
  disk space, and an account with UID and GID 1000 that may use sudo.
- [Tailscale](https://tailscale.com/download) signed in on it, with MagicDNS and HTTPS
  Certificates turned on in the admin console, and nothing else on ports
  443 and 8443 of its Tailscale address. The private node service needs local
  loopback port 4100.
- Optional: an OpenAI-compatible model server the machine can reach, without a key. Without one
  you get both consoles, and can add the agent later.

Run `./scripts/install-prerequisites.sh --check`. If it reports something missing, run
`sudo ./scripts/install-prerequisites.sh` and log in again.

## Set it up

From the checkout of a signed release:

```bash
./hive.sh trial up
```

It asks whether to go ahead, for a directory, and for a model server.

It ends with both addresses and the file that holds the first password. If a step fails, run the
same command again: it continues where it stopped.

Without questions:

```bash
./hive.sh trial up --yes --model-url http://models.example.com:8080/v1 --model NAME
```

## Check and remove it

```bash
./hive.sh trial status
./hive.sh trial remove
```

`remove` deletes both servers with their data, the host agent and its account, every agent it
made, and the directory. Docker, its images and Node.js stay, and so do
small leftovers: empty Hive folders, npm's download cache and one empty Docker volume.

## How it fits together

| Part | Where |
| --- | --- |
| Ops console, and Magnus for the host agent | The machine's Tailscale name, HTTPS port 443 |
| Agent console and host agent | The same name, HTTPS port 8443 |
| Configuration and receipt | `~/.config/hive/trial-ops`, `trial-agents` and `trial` |

Both consoles show a line saying that this is a trial. `doctor` reports the shared machine as a warning.
