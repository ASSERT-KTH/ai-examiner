## AI-powered digital twin of Monperrus examiner.

## Concept

I share a prompt that captures what is an acceptable master's thesis, per my instituion, my field and my own standards.
The student runs the prompt and reports to me the full transcript and the exact model used.

## Protocol

* The student runs the prompt in this repo on their PDF and reports the full transcript and the exact model used over email.
* The student runs [check-hallucinations](https://pypi.org/project/check-hallucinations/) on the bibtex file.

## Usage

```sh
./run-thesis.sh --package https://github.com/OWNER/REPO/releases/tag/TAG thesis.pdf          # Codex (default)
./run-thesis.sh --claude --package https://zenodo.org/records/ID thesis.pdf                   # Claude
```

`--package` is the thesis's replication package: a GitHub repository or release URL, a Zenodo record or DOI, or a local directory. The examiner must inspect it (see Verification in `prompt.md`): many methodological flaws, such as model inputs that leak the expected answer, are visible only in the experimental data. The model runs without network access, so the script downloads the package into the run directory beforehand. Without `--package`, the evaluation is provisional and cannot be PASS.

Each run is saved in a subfolder of the thesis's own folder, `<thesis dir>/<thesis>-<timestamp>-<engine>/`: `evaluation.md`, the full `transcript.jsonl`, a copy of `prompt.md`, the downloaded `package/`, and `metadata.txt` (model, CLI version, SHA-256 of the PDF and prompt, package source). Send the directory with the email, without `package/`.

`metadata.txt` always names the exact model that ran: `model=` is read from Claude's transcript, or for Codex from `--model` or `config.toml`. Codex refuses to start when neither names a model; a Claude run whose transcript names no model is recorded as `model=UNRESOLVED` and exits with status 3, so re-run it with `--model`.

## Rationales

I've given hundred of times the same feedback on theses. Students do many common mistakes in their learning path, and it's OK.

We this protocol:
- students get better feedback: faster, more elaborated, as many times as they need
- faculty save valuable time

Threats: if the student makes an autonomous loop, no learning happens. But this would also happen with human produced feedback.


