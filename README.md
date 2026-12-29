# <img src=".github/assets/agitate.png" height="120" align="center" alt=""> Agitate

Advanced Git and GitHub abstractions for Neovim.

<!-- panvimdoc-ignore-start -->

![Creating a repository from Neovim: its page is a 404 before the command and exists after it](./.github/assets/repo-create.gif)

<details>
  <summary>Turn the current directory into that repository</summary>

![AgitateRepoInit writes the README, commits and pushes, and the empty repository page now shows it](./.github/assets/repo-init.gif)

</details>

<details>
  <summary>Create a branch and push it</summary>

![AgitateBranchCreateCheckoutAndPush adds a branch that then appears on the branches page](./.github/assets/branch-create.gif)

</details>

<details>
  <summary>Open a pull request</summary>

![AgitatePrCreate opens a buffer for the title and body, and writing it opens the pull request](./.github/assets/pr-create.gif)

</details>

<details>
  <summary>List, view and merge pull requests</summary>

![A pull request opened from the list and merged after a confirmation](./.github/assets/pr-merge.gif)

</details>

<details>
  <summary>Open, view and list issues</summary>

![AgitateIssueCreate opens an issue, which is then viewed and listed](./.github/assets/issue.gif)

</details>

<details>
  <summary>Add a .gitignore and a license</summary>

![AgitateFileGitignore and AgitateFileLicense write both files from GitHub templates](./.github/assets/files.gif)

</details>

<details>
  <summary>Make a repository private</summary>

![AgitateRepoVisibility makes the repository private, so its public page becomes a 404](./.github/assets/repo-visibility.gif)

</details>

<!-- panvimdoc-ignore-end -->

## Features

Agitate provides a few "api" functions that you can
call from the command line or keybindings.
They are all prefixed with `:Agitate` and grouped by **_context_**.

Every agitate command starts with `:Agitate` and is followed by the
context and the action. Example:

```vim
:AgitateRepoCreate
```

### Available contexts

- **Repo**: Actions that affect the repository as a whole.
- **Branch**: Actions that affect the branches of the repository.
- **File**: Generates the files a repository is expected to carry.
- **Pr**: Actions on the pull requests of the repository.
- **Issue**: Actions on the issues of the repository.
- **Op**: What Agitate itself has in flight.
- **Token**: The credential Agitate talks to GitHub with.

You can easily verify what the commands are and what they do by looking at the
[files in the `api` directory](./lua/agitate/api). But here's a quick overview:

#### Repo

- `:AgitateRepoCreate` - Create a new remote repository on GitHub.  
  Uses the repository name provided as an optional argument **_or_** the current
  directory as the repository name if no argument is provided.

- `:AgitateRepoInit` - Initializes the current directory as a GitHub
  repository.  
  Takes `-r` for the repository name and `-u` for the username or organization,
  in that order if you pass them positionally. Defaults to the current directory
  name and the configured username.  
  This command basically does what GitHub tells you to do to contribute to a
  newly created repository. The `origin` remote it adds uses the protocol set by
  `repo.init.remote_protocol`.

- `:AgitateRepoClone` - Clone a GitHub repository into the working directory.  
  Takes `-r` for `owner/repo`, or a bare name to clone one of your own, and `-d`
  for where to put it, in that order if you pass them positionally. The
  destination defaults to the repository name under the working directory; a
  path is taken as the path it is, `~` included, and an empty directory that is
  already there is cloned into, as `git clone` would. A destination holding
  anything is refused. The protocol is the one `repo.init.remote_protocol`
  sets.  
  The clone runs in the background with a progress bar in `:AgitateOpList`, and
  is there to cancel from the moment the command is given. Cancelling it usually
  leaves nothing behind, since git removes its own partial clone; whatever does
  survive is removed, and that removal shows up in the list as an operation of
  its own. A directory you made yourself is emptied rather than removed, since
  it was empty when the clone started and the directory is yours. The working
  directory is not changed on completion: the list opens the clone with `o`.  
  Cloning something public never asks you for anything. Over `ssh` nothing is
  resolved at all, and over `https` a token already resolved this session is
  used as it stands; with none, Agitate asks GitHub whether the repository is
  public and clones it with no credential if it is. Only a repository that is
  private, absent, or whose visibility could not be read looks for a
  credential, and it looks in order: the session's, then `gh`, and your
  configured command last, since that is the one that can stop and ask you for
  something. A clone git refuses for authentication says so and drops the
  credential it used, so pressing `r` on the operation resolves a fresh one.
- `:AgitateRepoVisibility` - Change a repository between public and private.  
  Takes `-v` for the visibility (`public` or `private`, required), `-u` for the
  owner and `-r` for the repository, in that order if you pass them
  positionally, so `public acme agitate` means acme's `agitate`. The repository and owner default to whatever the `origin`
  remote points at, so inside a checkout you only need the visibility. Outside
  one, or with a remote that is not GitHub, pass both `-u` and `-r`.  
  Making a repository public asks for confirmation first.

#### File

- `:AgitateFileGitignore` - Add a `.gitignore` from a GitHub template.  
  Takes `-t` for the template name. Without it, the available templates are
  offered for selection.

- `:AgitateFileLicense` - Add a `LICENSE` from a GitHub template.  
  Takes `-l` for the license key (such as `mit`) and `-a` for the copyright
  holder. Without `-l` the licenses are offered for selection. The holder
  defaults to `file.license.author`, then to `github_username`.  
  The `[year]` and `[fullname]` placeholders GitHub leaves in the template are
  filled in before the file is written.

- `:AgitateFileFunding` - Add a `.github/FUNDING.yml`.  
  Takes `-u` for the username, defaulting to the configured one.

All three ask before replacing a file that already exists.

#### Pr

These work out the repository from the `origin` remote, so inside a checkout
you rarely need to name it. `-u` and `-r` override the owner and repository
anywhere below.

- `:AgitatePrCreate` - Open a new pull request.  
  Takes `-H` for the head branch and `-B` for the base, in that order if you
  pass them positionally. Head defaults to the current branch and base to the
  repository's default branch.  
  Opens a scratch buffer: the first line is the title, the rest is the body.

- `:AgitatePrList` - List the pull requests. Takes `-s` for the state.  
  In the list: `<CR>` views, `o` opens in the browser, `c` comments, `m` merges,
  `x` closes and `q` quits.

- `:AgitatePrView` - View a pull request and its comments. Takes `-n`.

- `:AgitatePrComment` - Comment on a pull request. Takes `-n`.

- `:AgitatePrMerge` - Merge a pull request.  
  Takes `-n` and `-m` for the method (`merge`, `squash` or `rebase`,
  defaulting to `merge`).  
  Refuses when GitHub reports the pull request as unmergeable, and asks for
  confirmation before merging.

- `:AgitatePrClose` / `:AgitatePrReopen` - Close or reopen a pull request.
  Takes `-n`.  
  Neither asks for confirmation, since both are reversible. The notification
  reports the state GitHub came back with, so closing something already closed
  says so.

- `:AgitatePrReview` - Submit a review verdict. Takes `-n`.  
  Pick approve, request changes or comment, then write the review in the
  buffer that opens. Anything but an approval needs a body, which is checked
  before the request so a refusal cannot take the text with it.

- `:AgitatePrApprove` - Approve a pull request. Takes `-n`.  
  No picker and no buffer, since an approval needs no body.

Both read the pull request first and pin the verdict to the commit that is at
its head, so the notification names what the review landed on. Neither submits
when that read fails.

- `:AgitatePrCheckout` - Check a pull request out as a local branch. Takes `-n`,
  `-u` and `-r`, in that order if you pass them positionally.  
  Fetches `refs/pull/<n>/head`, which works whether or not the head is a fork.
  Only from a clone of the repository the pull request belongs to: `origin` is
  what answers for that number, so a mismatch is refused rather than fetched.
  The
  branch is named after the head ref, or `pr-<n>-<ref>` when the head comes from
  a fork, where the bare name can collide. A local branch of that name already
  there is a refusal rather than a force: fetching over it could discard commits
  that exist nowhere else.
- `:AgitatePrDiff` - Show a pull request as a unified diff. Takes `-n`, `-u` and
  `-r`.  
  Opens a read only buffer with `filetype=diff`. GitHub refuses to generate a
  diff that is too large, and the report then points at the pull request's page,
  which is the only place left to read it.

#### Issue

Every issue command works out the repository from the `origin` remote, so
inside a checkout you rarely need to name it. `-u` and `-r` override the owner
and repository anywhere below.

- `:AgitateIssueCreate` - Open a new issue.  
  Opens a scratch buffer: the first line is the title, the rest is the body.
  Write the buffer to submit, close it without writing to abandon.

- `:AgitateIssueList` - List the issues of a repository.  
  Takes `-s` for the state (`open`, `closed` or `all`, defaulting to `open`).  
  In the list: `<CR>` views, `o` opens in the browser, `c` comments, `x` closes
  and `q` quits.

- `:AgitateIssueView` - View a single issue and its comments. Takes `-n`.

- `:AgitateIssueComment` - Comment on an issue. Takes `-n`.

- `:AgitateIssueClose` / `:AgitateIssueReopen` - Close or reopen an issue.
  Takes `-n`.

#### Branch

- `:AgitateBranchCreateCheckoutAndPush` - Create a new branch from the current
  one, checkout to it and push it to the remote repository.  
  Requires the branch name as an argument.

- `:AgitateBranchDelete` - Delete a named branch locally and, when it has one,
  its remote counterpart.  
  Takes `-b` for the branch and `-r` for the remote, in that order if you pass
  them positionally. The branch is required, so calling the command with no
  arguments is an error rather than a shorthand; the remote defaults to
  `origin`.  
  Asks for confirmation first, and offers a force delete for a branch that
  still holds unmerged commits. It will not delete the branch you are on:
  check out another one first, then name it.

#### Op

- `:AgitateOpList` - List what Agitate has in flight, and what it finished in
  the last five minutes.  
  In the list: `<CR>` shows what an operation has written, `x` cancels it, `r`
  retries it, `o` opens what it concerns, `C` forgets the finished ones and `q`
  quits. Reading an operation's output does not close the list: `q` there comes
  back to it. A retry re-runs the command the operation was started by, as a
  new entry in the list, and says what it re-ran before it starts. Not
  everything can be retried: a step that belonged to a longer command would
  half-finish it, and a request keeps nothing to re-run yet. The list says
  which it is when you press the key.  
  Running work shows how long it has been going, finished work how long before
  the record is forgotten. Work that reports a fraction gets a bar and the name
  of the phase it is measuring, since a clone runs two of them and the bar
  refills between the first and the second. A request shows no bar: GitHub
  reports no progress for one, so a bar would be a guess. It has nothing to
  open either, since the only address it knows is the API endpoint.

#### Token

- `:AgitateTokenReload` - Resolve the GitHub access token again.  
  Takes no arguments. Agitate resolves the token once per session, so this is
  what you run after rotating it or unlocking your password manager. It reports
  which source answered and never prints the token itself.

### Health

`:checkhealth agitate` reports whether Agitate can do its job: the editor
version, `curl` and `git`, vim-fugitive, whether a token resolved and from
where, what scopes it carries, the login, and whether the current directory has
an `origin` Agitate understands.

Resolving the token and the login is not instant, so on a cold cache those lines
read as pending and their answers arrive as notifications. Both are cached for
the session, so a second run reports them in place. The scopes and the `origin`
line are a network call and a git call, so they answer on their own schedule
every time.

## Usage

You can use the commands directly from the command line, but it is recommended
to bind them to a keybinding to be able to use `Agitate` with less friction.

vimscript:

```vim
nnoremap <leader>gil :AgitateRepoInit
nnoremap <leader>gir :AgitateRepoCreate
nnoremap <leader>gbp :AgitateBranchCreateCheckoutAndPush
```

lua:

```lua
vim.keymap.set('n', '<leader>gil', ':AgitateRepoInit ')
vim.keymap.set('n', '<leader>gir', ':AgitateRepoCreate ')
vim.keymap.set('n', '<leader>gbp', ':AgitateBranchCreateCheckoutAndPush ')
```

**Note**: It is recommended to **_NOT_** include `<CR>` (Enter key) in the command
keybinding, and also to leave a single trailing space after the command so you can
easily provide the arguments when using the keybinding. The trailing whitespace is
ignored if you don't provide any arguments, you can just press enter.

## Installation

> Agitate assumes you already use tpope's [vim-fugitive](github.com/tpope/vim-fugitive).
> If you don't, you should install it as well.

Install using your favorite package manager, for example [lazy](github.com/folke/lazy.nvim):

```lua
use {
  'c0dorna/agitate.nvim',
  config = function()
    require('agitate').setup({
      -- your configuration here
    })
  end,
}
```

## Configuration

Agitate talks to the GitHub API with your access token, and builds URLs from your
GitHub username. Neither has to be written in your configuration: if you have
[gh](https://cli.github.com) installed and logged in, Agitate reads the token from
`gh auth token` and the login from `gh api user`, so an empty configuration works.

If you would rather keep the token in a password manager, set
`github_access_token_cmd` to a command that prints it. A table is the exact
argument vector, a string runs through `sh -c` so a pipeline works. The token is
the first line of what the command prints, so an entry that carries metadata
below it works as it stands. The command runs once per session, gets ten seconds
to answer, and its output never reaches a buffer, a message or the operations
list. It is also the only source that can stop and ask you for something, so
work that may not need a credential at all, cloning a public repository for
instance, asks `gh` and the session cache first and runs the command only when
it turns out to be needed.

Resolution order is `github_access_token`, then `github_access_token_cmd`, then
`gh auth token`. The **Repo** commands only work with GitHub repositories for now.

Currently, Agitate supports the following options with the following defaults:

```lua
require('agitate').setup({
  github_username = nil, -- your github username, or let `gh` answer
  github_access_token = nil, -- your github access token, written down
  github_access_token_cmd = nil, -- or a command that prints it: a string or an argument vector

  repo = { -- Repository configuration
    init = { -- Initializing repositories context
      show_status = false, -- show the status of the repository after initializing it
      first_commit_message = 'first commit', -- message to use when initializing locally
      remote_protocol = 'https', -- protocol for the `origin` remote: 'https' or 'ssh'
    },
  },

  file = { -- File generation configuration
    license = {
      author = nil, -- copyright holder for a generated LICENSE, defaults to github_username
    },
  },
}

```

## Roadmap

Still `todo!()`. Features planned for implementation

- [x] Branch functions:

  - [x] Create a new branch from the current one, checkout to it and push it to remote.
  - [x] Delete a branch both locally and from the remote repository.

- [x] Repository functions:

  - [x] Initialize a local repository.
    - [x] Initialize a repository with explicit name parameter
    - [x] Initialize an Organization repository
    - [x] Choose between an `https` and an `ssh` remote

  - [x] Create a new remote repository on GitHub.
    - [x] Create repository with explicit name parameter
    - [x] Create Organization repository.
    - [x] Create private repository

  - [x] Add visibility function (change repo public / private)
  - [x] Clone a repository, in the background and cancellable

- [x] File generation functions:
  - [x] Add `.gitignore` from GitHub template
  - [x] Add `LICENSE` from GitHub template
  - [x] Add `.github/FUNDING.yml`

- [x] Issues & PRs:
  - [x] Open, list, view, comment on, close and reopen issues.
  - [x] Open, list, view, comment on, merge, close and reopen pull requests.
  - [x] Review a pull request: comment, approve, or request changes.
  - [x] Check a pull request out, and read it as a diff.

- [x] Everything else a command needs:
  - [x] Run every git command in the background, with progress and a cancel.
  - [x] `:checkhealth agitate`, and `:help agitate` generated from this file.
  - [x] Resolve the access token from a command or from `gh`, so it need not
        be written down.

- [ ] Project functions:
  - Blocked. The classic Projects REST API has been sunset and Projects V2 is
    reachable only through GraphQL, so this needs a GraphQL client alongside
    the REST one and a token carrying the `project` scope. Worth revisiting
    once the REST backed features have landed.

## Contributing

Contributions are welcome! Feel free to open an issue or a pull request.

## License

This project is licensed under the MIT License -
see the [LICENSE](./LICENSE) file for details.
