# Try Hive on one machine

`hive.sh trial up` sets up an Ops server, an Agent server and a first agent on one Linux machine.

**Read this first**

- It is for looking around only. Both servers share the machine, so nothing isolates them. A real
  installation uses [separate machines](QUICKSTART.md).
- It cannot be upgraded, restored or joined to a real server. Remove it and start fresh instead.
- You reach it through Tailscale. Anyone your Tailscale policy lets reach the machine can open the
  sign-in page.
- Both names appear in public certificate logs.
- The two certificates last 90 days and are not renewed.

## What you need

- Ubuntu 22.04 or 24.04, or Debian 12 or 13, without Hive on it. 8 GB of memory, 20 GB of free
  disk space, and an account with UID and GID 1000 that may use sudo.
- [Tailscale](https://tailscale.com/download) signed in on it, with MagicDNS and HTTPS
  Certificates turned on in the admin console, and nothing else on port 443 of its Tailscale address.
- Optional: an OpenAI-compatible model server the machine can reach, without a key. Without one
  you get both consoles, and can add the agent later.

Run `./scripts/install-prerequisites.sh --check`. If it reports something missing, run
`sudo ./scripts/install-prerequisites.sh` and log in again.

## Set it up

From the checkout of a signed release:

```bash
./hive.sh trial up
```

It asks whether to go ahead, for a directory, and for a model server. Then it prints a Tailscale
sign-in link: open it and sign in to the same tailnet. The Agent console needs a name of its own,
because Hive does not run agents on a server that has the Ops server's name.

It ends with both addresses and the file that holds the first password. If a step fails, run the
same command again: it continues where it stopped.

Without questions:

```bash
./hive.sh trial up --yes --auth-key-file KEY --model-url http://models.example.com:8080/v1 --model NAME
```

`KEY` is a file only you can read, with a Tailscale auth key.

## Check and remove it

```bash
./hive.sh trial status
./hive.sh trial remove
```

`remove` deletes both servers with their data, the host agent and its account, every agent it
made, the second Tailscale node and the directory. Docker, its images and Node.js stay. If
`hive-trial-agents` is still listed in the Tailscale admin console, delete it there.

## How it fits together

| Part | Where |
| --- | --- |
| Ops console, and Magnus for the host agent | The machine's own Tailscale name, ports 443 and 4000 |
| Agent console and host agent | A second Tailscale name, ports 443 and 4100 |
| That second name | A container without privileges that relays the two ports. It does not decrypt them |
| Configuration and receipt | `~/.config/hive/trial-ops`, `trial-agents` and `trial` |

Both consoles show a line saying that this is a trial. `doctor` reports the shared machine as a warning.
