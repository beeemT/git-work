defmodule GitWork.Commands.SyncTest do
  use ExUnit.Case

  import ExUnit.CaptureIO

  alias GitWork.Commands.{Sync, Checkout}

  setup do
    old_cwd = File.cwd!()
    tmp = Path.join(System.tmp_dir!(), "gw_sync_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      File.cd!(old_cwd)
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp}
  end

  test "prunes worktree whose remote branch was deleted", %{tmp: tmp} do
    project = GitWork.TestHelper.create_gw_project(tmp)
    origin = Path.join(tmp, "origin.git")

    # Create remote branch, fetch, checkout
    GitWork.TestHelper.create_remote_branch(origin, "feature-stale")
    System.cmd("git", ["fetch", "--all"], cd: Path.join(project, ".bare"))

    File.cd!(Path.join(project, "main"))

    {:ok, _} = Checkout.run(["-b", "feature-stale"], :text)
    assert File.dir?(Path.join(project, "feature-stale"))

    # Go back to main before deleting
    File.cd!(Path.join(project, "main"))

    # Merge the branch locally so normal sync can prune it safely.
    {_, 0} =
      System.cmd("git", ["merge", "--ff-only", "feature-stale"], cd: Path.join(project, "main"))

    # Delete the branch on remote
    GitWork.TestHelper.delete_remote_branch(origin, "feature-stale")

    # Sync should prune it
    assert {:ok, _} = Sync.run([], :text)

    refute File.dir?(Path.join(project, "feature-stale"))
  end

  test "--dry-run shows candidates without removing", %{tmp: tmp} do
    project = GitWork.TestHelper.create_gw_project(tmp)
    origin = Path.join(tmp, "origin.git")

    GitWork.TestHelper.create_remote_branch(origin, "feature-dry")
    System.cmd("git", ["fetch", "--all"], cd: Path.join(project, ".bare"))

    File.cd!(Path.join(project, "main"))

    {:ok, _} = Checkout.run(["-b", "feature-dry"], :text)
    File.cd!(Path.join(project, "main"))

    # Merge the branch locally so normal sync can prune it safely.
    {_, 0} =
      System.cmd("git", ["merge", "--ff-only", "feature-dry"], cd: Path.join(project, "main"))

    GitWork.TestHelper.delete_remote_branch(origin, "feature-dry")

    # Dry run
    assert {:ok, _} = Sync.run(["--dry-run"], :text)

    # Worktree should still exist
    assert File.dir?(Path.join(project, "feature-dry"))
  end

  test "skips protected stale worktrees while pruning eligible siblings", %{tmp: tmp} do
    branches = ["clean", "unmerged", "ignored", "dirty"]
    {project, bare} = stale_worktrees(tmp, branches, ["clean", "ignored", "dirty"])

    File.write!(Path.join(bare, "info/exclude"), "cache.bin\ncache-data/\n")
    File.write!(Path.join(project, "ignored/cache.bin"), "keep me\n")
    File.mkdir_p!(Path.join(project, "ignored/cache-data"))
    File.write!(Path.join(project, "ignored/cache-data/HEAD"), "not a Git repository\n")
    tracked = Path.join(project, "dirty/README.md")
    original = File.read!(tracked)
    File.write!(tracked, "modified\n")

    preview =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--dry-run"], :text)
      end)

    assert_skip(preview, "unmerged", "not merged into HEAD")
    assert_skip(preview, "ignored", "ignored files")
    assert_skip(preview, "dirty", "staged, unstaged, or untracked changes")
    assert preview =~ "would prune:"
    [_, candidates] = String.split(preview, "would prune:", parts: 2)
    candidate_lines = Enum.filter(String.split(candidates, "\n"), &String.contains?(&1, " -> "))
    assert Enum.any?(candidate_lines, &String.contains?(&1, "clean"))
    refute Enum.any?(candidate_lines, &String.contains?(&1, "unmerged"))
    refute Enum.any?(candidate_lines, &String.contains?(&1, "ignored"))
    refute Enum.any?(candidate_lines, &String.contains?(&1, "dirty"))

    for branch <- branches do
      assert File.dir?(Path.join(project, branch))
      assert_branch(bare, branch, true)
    end

    assert File.read!(Path.join(project, "ignored/cache.bin")) == "keep me\n"
    assert File.read!(tracked) == "modified\n"

    force_preview =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--dry-run", "--force"], :text)
      end)

    assert_skip(force_preview, "ignored", "ignored files")
    assert_skip(force_preview, "dirty", "staged, unstaged, or untracked changes")
    [_, force_candidates] = String.split(force_preview, "would prune:", parts: 2)

    assert Enum.any?(String.split(force_candidates, "\n"), fn line ->
             String.contains?(line, "unmerged") and String.contains?(line, " -> ")
           end)

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run([], :text)
      end)

    assert_skip(warnings, "unmerged", "not merged into HEAD")
    assert_skip(warnings, "ignored", "ignored files")
    assert_skip(warnings, "dirty", "staged, unstaged, or untracked changes")
    refute File.exists?(Path.join(project, "clean"))
    assert_branch(bare, "clean", false)

    for branch <- ["unmerged", "ignored", "dirty"] do
      assert File.dir?(Path.join(project, branch))
      assert_branch(bare, branch, true)
    end

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--prune-ignored"], :text)
      end)

    assert_skip(warnings, "unmerged", "not merged into HEAD")
    assert_skip(warnings, "dirty", "staged, unstaged, or untracked changes")

    for branch <- ["clean", "ignored"] do
      refute File.exists?(Path.join(project, branch))
      assert_branch(bare, branch, false)
    end

    for branch <- ["unmerged", "dirty"] do
      assert File.dir?(Path.join(project, branch))
      assert_branch(bare, branch, true)
    end

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--force"], :text)
      end)

    assert_skip(warnings, "dirty", "staged, unstaged, or untracked changes")
    refute File.exists?(Path.join(project, "unmerged"))
    assert_branch(bare, "unmerged", false)

    assert File.read!(tracked) == "modified\n"
    File.write!(tracked, original)
    untracked = Path.join(project, "dirty/untracked-user-work")
    File.write!(untracked, "untracked\n")

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--force", "--prune-ignored"], :text)
      end)

    assert_skip(warnings, "dirty", "staged, unstaged, or untracked changes")
    assert File.read!(untracked) == "untracked\n"
    assert_branch(bare, "dirty", true)
  end

  test "preserves nested linked and bare repositories under an ignored directory", %{tmp: tmp} do
    branches = ["a-outer", "b-bare", "c-fifo", "z-eligible"]
    {project, bare} = stale_worktrees(tmp, branches, branches)
    outer = Path.join(project, "a-outer")
    nested = Path.join(outer, "ignored-container/nested")
    external = GitWork.TestHelper.create_normal_repo(tmp)
    bare_checkout = Path.join(project, "b-bare")
    nested_bare = Path.join(bare_checkout, "ignored-container/local.git")
    fifo = Path.join(project, "c-fifo/ignored-container/HEAD")
    eligible = Path.join(project, "z-eligible")

    File.write!(Path.join(bare, "info/exclude"), "ignored-container/\n")
    File.mkdir_p!(Path.dirname(nested))

    {_, 0} =
      System.cmd("git", ["worktree", "add", "-b", "external-linked", nested, "main"],
        cd: external
      )

    nested_git = Path.join(nested, ".git")
    nested_file = Path.join(nested, "README.md")
    assert File.regular?(nested_git)
    git_file = File.read!(nested_git)
    assert git_file =~ "gitdir: "
    File.write!(nested_file, "external user work\n")

    File.mkdir_p!(Path.dirname(nested_bare))
    {_, 0} = System.cmd("git", ["clone", "--bare", external, nested_bare])
    {nested_bare_oid, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: nested_bare)

    File.mkdir_p!(Path.dirname(fifo))
    {_, 0} = System.cmd("mkfifo", [fifo])

    assert {_, 0} =
             System.cmd("git", ["check-ignore", "-q", "ignored-container/nested/README.md"],
               cd: outer
             )

    assert {"", 0} = System.cmd("git", ["status", "--porcelain"], cd: outer)
    assert {"", 0} = System.cmd("git", ["status", "--porcelain"], cd: bare_checkout)
    {outer_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/a-outer"], cd: bare)
    outer_git = Path.join(outer, ".git")
    outer_pointer = File.read!(outer_git)

    preview =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--dry-run", "--prune-ignored"], :text)
      end)

    assert_skip(preview, "a-outer", "nested Git repository or worktree")
    assert_skip(preview, "b-bare", "nested bare Git repository")
    assert_skip(preview, "c-fifo", "HEAD is not a regular file or symlink")
    [_, candidates] = String.split(preview, "would prune:", parts: 2)
    candidate_lines = Enum.filter(String.split(candidates, "\n"), &String.contains?(&1, " -> "))
    assert length(candidate_lines) == 1
    assert hd(candidate_lines) =~ "z-eligible"
    assert File.dir?(eligible)
    assert_branch(bare, "z-eligible", true)
    assert File.regular?(nested_git)
    assert File.read!(nested_git) == git_file
    assert File.read!(nested_file) == "external user work\n"
    assert {^outer_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/a-outer"], cd: bare)

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--prune-ignored"], :text)
      end)

    assert_skip(warnings, "a-outer", "nested Git repository or worktree")
    assert_skip(warnings, "b-bare", "nested bare Git repository")
    assert_skip(warnings, "c-fifo", "HEAD is not a regular file or symlink")
    refute File.exists?(eligible)
    assert_branch(bare, "z-eligible", false)
    assert File.dir?(outer)
    assert File.regular?(nested_git)
    assert File.read!(nested_git) == git_file
    assert File.read!(nested_file) == "external user work\n"
    assert {^outer_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/a-outer"], cd: bare)
    assert {" M README.md\n", 0} = System.cmd("git", ["status", "--porcelain"], cd: nested)
    assert_branch(bare, "b-bare", true)
    assert {^nested_bare_oid, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: nested_bare)
    assert_branch(bare, "c-fifo", true)
    assert {:ok, %File.Stat{type: :other}} = File.lstat(fifo)
    assert File.read!(outer_git) == outer_pointer

    {registrations, 0} = System.cmd("git", ["worktree", "list", "--porcelain", "-z"], cd: bare)
    assert registrations =~ "worktree #{outer}\0"
    refute registrations =~ "worktree #{eligible}\0"
  end

  test "preserves an external checkout hidden inside a tracked directory", %{tmp: tmp} do
    branches = ["a-outer", "z-eligible"]
    {project, bare} = stale_worktrees(tmp, branches, branches)
    outer = Path.join(project, "a-outer")
    nested = Path.join(outer, "tracked-directory")
    nested_file = Path.join(nested, "README.md")
    external = GitWork.TestHelper.create_normal_repo(tmp)
    tracked_content = "outer tracked bytes and nested user work\n"

    File.mkdir_p!(nested)
    File.write!(nested_file, tracked_content)
    File.cp!(Path.join(external, "src.ex"), Path.join(nested, "src.ex"))
    {_, 0} = System.cmd("git", ["add", "tracked-directory"], cd: outer)

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Test",
          "-c",
          "user.email=test@test.com",
          "commit",
          "-m",
          "track nested file"
        ],
        cd: outer
      )

    File.rename!(nested, Path.join(tmp, "saved-tracked-directory"))

    {_, 0} =
      System.cmd("git", ["worktree", "add", "-b", "external-tracked", nested, "main"],
        cd: external
      )

    {nested_head, 0} = System.cmd("git", ["show", "HEAD:README.md"], cd: nested)
    refute nested_head == tracked_content
    File.write!(nested_file, tracked_content)
    nested_git = Path.join(nested, ".git")
    git_file = File.read!(nested_git)

    File.write!(Path.join(bare, "info/exclude"), "cache.bin\n")
    File.write!(Path.join(outer, "cache.bin"), "unrelated cache\n")

    assert {"", 0} = System.cmd("git", ["status", "--porcelain"], cd: outer)

    assert {"!! cache.bin\0", 0} =
             System.cmd(
               "git",
               ["status", "--porcelain=v1", "--untracked-files=all", "--ignored=matching", "-z"],
               cd: outer
             )

    assert {" M README.md\n", 0} = System.cmd("git", ["status", "--porcelain"], cd: nested)
    {outer_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/a-outer"], cd: bare)

    preview =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--dry-run", "--force", "--prune-ignored"], :text)
      end)

    assert_skip(preview, "a-outer", "nested Git repository or worktree")
    [_, candidates] = String.split(preview, "would prune:", parts: 2)
    candidate_lines = Enum.filter(String.split(candidates, "\n"), &String.contains?(&1, " -> "))
    assert length(candidate_lines) == 1
    assert hd(candidate_lines) =~ "z-eligible"
    assert File.dir?(Path.join(project, "z-eligible"))
    assert_branch(bare, "z-eligible", true)
    assert File.read!(nested_git) == git_file
    assert File.read!(nested_file) == tracked_content
    assert {^outer_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/a-outer"], cd: bare)

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--force", "--prune-ignored"], :text)
      end)

    assert_skip(warnings, "a-outer", "nested Git repository or worktree")
    refute File.exists?(Path.join(project, "z-eligible"))
    assert_branch(bare, "z-eligible", false)
    assert File.dir?(outer)
    assert File.read!(nested_git) == git_file
    assert File.read!(nested_file) == tracked_content
    assert {^outer_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/a-outer"], cd: bare)
    assert {" M README.md\n", 0} = System.cmd("git", ["status", "--porcelain"], cd: nested)
  end

  @tag skip: :os.type() != {:unix, :linux} or :file.native_name_encoding() != :utf8
  test "preserves a worktree containing an opaque raw filename", %{tmp: tmp} do
    branches = ["a-opaque", "z-eligible"]
    {project, bare} = stale_worktrees(tmp, branches, branches)
    outer = Path.join(project, "a-opaque")
    raw_file = Path.join(outer, <<"opaque-", 255>>)
    File.write!(Path.join(bare, "info/exclude"), "opaque-*\n")
    File.write!(raw_file, "user data\n")

    preview =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--dry-run", "--prune-ignored"], :text)
      end)

    assert_skip(preview, "a-opaque", "raw filename")
    [_, candidates] = String.split(preview, "would prune:", parts: 2)
    candidate_lines = Enum.filter(String.split(candidates, "\n"), &String.contains?(&1, " -> "))
    assert length(candidate_lines) == 1
    assert hd(candidate_lines) =~ "z-eligible"
    assert File.read!(raw_file) == "user data\n"
    assert_branch(bare, "a-opaque", true)
    assert_branch(bare, "z-eligible", true)

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--prune-ignored"], :text)
      end)

    assert_skip(warnings, "a-opaque", "raw filename")
    assert File.read!(raw_file) == "user data\n"
    assert_branch(bare, "a-opaque", true)
    refute File.exists?(Path.join(project, "z-eligible"))
    assert_branch(bare, "z-eligible", false)
  end

  test "preserves nested worktrees and populated submodules", %{tmp: tmp} do
    branches = ["a-outer", "b-submodule", "c-old-submodule", "z-eligible"]
    {project, bare} = stale_worktrees(tmp, branches, branches)
    outer = Path.join(project, "a-outer")
    outer_alias = Path.join(project, "A-OUTER")
    nested_outer = if File.dir?(outer_alias), do: outer_alias, else: outer
    nested = Path.join(nested_outer, "ignored-container/nested")
    submodule_checkout = Path.join(project, "b-submodule")
    submodule = Path.join(submodule_checkout, "dependency")
    old_checkout = Path.join(project, "c-old-submodule")
    old_submodule = Path.join(old_checkout, "dependency")

    File.write!(Path.join(bare, "info/exclude"), "ignored-container/\n")
    File.mkdir_p!(Path.dirname(nested))
    {_, 0} = System.cmd("git", ["worktree", "add", "-b", "nested", nested, "main"], cd: bare)
    {_, 0} = System.cmd("git", ["worktree", "lock", nested], cd: bare)
    File.write!(Path.join(nested, "README.md"), "nested user work\n")

    dependency_repo = GitWork.TestHelper.create_normal_repo(tmp)

    {_, 0} =
      System.cmd(
        "git",
        ["-c", "protocol.file.allow=always", "submodule", "add", dependency_repo, "dependency"],
        cd: submodule_checkout
      )

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Test",
          "-c",
          "user.email=test@test.com",
          "commit",
          "-m",
          "add submodule"
        ],
        cd: submodule_checkout
      )

    {_, 0} = System.cmd("git", ["clone", dependency_repo, old_submodule])
    {old_head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: old_submodule)
    old_oid = String.trim(old_head)

    {_, 0} =
      System.cmd(
        "git",
        ["config", "-f", ".gitmodules", "submodule.old-dependency.path", "dependency"],
        cd: old_checkout
      )

    {_, 0} =
      System.cmd(
        "git",
        ["config", "-f", ".gitmodules", "submodule.old-dependency.url", dependency_repo],
        cd: old_checkout
      )

    {_, 0} =
      System.cmd("git", ["config", "submodule.old-dependency.active", "false"], cd: old_checkout)

    {_, 0} = System.cmd("git", ["add", ".gitmodules"], cd: old_checkout)

    {_, 0} =
      System.cmd(
        "git",
        ["update-index", "--add", "--cacheinfo", "160000,#{old_oid},dependency"],
        cd: old_checkout
      )

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Test",
          "-c",
          "user.email=test@test.com",
          "commit",
          "-m",
          "add old-form submodule"
        ],
        cd: old_checkout
      )

    assert File.dir?(Path.join(old_submodule, ".git"))
    refute File.exists?(Path.join(bare, "modules/old-dependency"))

    assert File.read!(Path.join(submodule, "README.md")) == "# Test\n"
    assert {"", 0} = System.cmd("git", ["status", "--porcelain"], cd: outer)
    assert {"", 0} = System.cmd("git", ["status", "--porcelain"], cd: submodule_checkout)
    assert {"", 0} = System.cmd("git", ["status", "--porcelain"], cd: old_checkout)

    protected_refs =
      for branch <- ["a-outer", "b-submodule", "c-old-submodule", "nested"], into: %{} do
        {oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/#{branch}"], cd: bare)
        {branch, oid}
      end

    preview =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--dry-run", "--force", "--prune-ignored"], :text)
      end)

    assert_skip(preview, "a-outer", "another registered worktree")
    assert_skip(preview, "b-submodule", "submodule")
    assert_skip(preview, "c-old-submodule", "submodule")
    [_, candidates] = String.split(preview, "would prune:", parts: 2)
    candidate_lines = Enum.filter(String.split(candidates, "\n"), &String.contains?(&1, " -> "))
    assert length(candidate_lines) == 1
    assert hd(candidate_lines) =~ "z-eligible"

    for branch <- branches do
      assert File.dir?(Path.join(project, branch))
      assert_branch(bare, branch, true)
    end

    assert File.read!(Path.join(nested, "README.md")) == "nested user work\n"
    assert File.read!(Path.join(submodule, "README.md")) == "# Test\n"
    assert File.read!(Path.join(old_submodule, "README.md")) == "# Test\n"
    assert {^old_head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: old_submodule)

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--force", "--prune-ignored"], :text)
      end)

    assert_skip(warnings, "a-outer", "another registered worktree")
    assert_skip(warnings, "b-submodule", "submodule")
    assert_skip(warnings, "c-old-submodule", "submodule")
    assert File.dir?(outer)
    assert File.read!(Path.join(nested, "README.md")) == "nested user work\n"
    assert File.read!(Path.join(submodule, "README.md")) == "# Test\n"
    assert File.read!(Path.join(old_submodule, "README.md")) == "# Test\n"
    assert File.dir?(Path.join(old_submodule, ".git"))
    assert {^old_head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: old_submodule)
    refute File.exists?(Path.join(project, "z-eligible"))
    assert_branch(bare, "z-eligible", false)

    for {branch, oid} <- protected_refs do
      assert {^oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/#{branch}"], cd: bare)
    end

    {registered, 0} = System.cmd("git", ["worktree", "list", "--porcelain"], cd: bare)

    assert Enum.any?(String.split(registered, "\n\n"), fn entry ->
             String.contains?(entry, "worktree #{nested}\n") and
               String.contains?(entry, "\nlocked")
           end)
  end

  test "skips current, locked, and missing worktrees without blocking a clean sibling", %{
    tmp: tmp
  } do
    branches = ["current", "locked", "missing", "eligible"]
    {project, bare} = stale_worktrees(tmp, branches, branches)

    {_, 0} = System.cmd("git", ["worktree", "lock", Path.join(project, "locked")], cd: bare)
    File.rm_rf!(Path.join(project, "missing"))
    File.mkdir_p!(Path.join(project, "current/nested"))
    File.cd!(Path.join(project, "current/nested"))

    warnings =
      capture_io(:stderr, fn ->
        assert {:ok, _} = Sync.run(["--force", "--prune-ignored"], :text)
      end)

    assert_skip(warnings, "current", "current directory")
    assert_skip(warnings, "locked", "locked")
    assert_skip(warnings, "missing", "does not exist")
    assert File.dir?(Path.join(project, "current"))
    assert File.dir?(Path.join(project, "locked"))
    refute File.exists?(Path.join(project, "missing"))
    refute File.exists?(Path.join(project, "eligible"))

    for branch <- ["current", "locked", "missing"] do
      assert_branch(bare, branch, true)
    end

    assert_branch(bare, "eligible", false)
  end

  test "keeps HEAD worktree when its remote and a same-name tag are gone", %{tmp: tmp} do
    project = GitWork.TestHelper.create_gw_project(tmp)
    bare = Path.join(project, ".bare")
    origin = Path.join(tmp, "origin.git")

    GitWork.TestHelper.create_remote_branch(origin, "feature-stale")
    System.cmd("git", ["fetch", "--all"], cd: bare)

    File.cd!(Path.join(project, "main"))
    {:ok, feature_path} = Checkout.run(["feature-stale"], :text)
    File.cd!(Path.join(project, "main"))

    {_, 0} =
      System.cmd("git", ["merge", "--ff-only", "feature-stale"], cd: Path.join(project, "main"))

    {main_oid, 0} = System.cmd("git", ["rev-parse", "refs/heads/main^{commit}"], cd: bare)
    main_readme = File.read!(Path.join(project, "main/README.md"))
    main_feature_file = File.read!(Path.join(project, "main/feature-stale.txt"))

    {_, 0} = System.cmd("git", ["tag", "main", "refs/heads/main"], cd: bare)

    GitWork.TestHelper.delete_remote_branch(origin, "feature-stale")
    GitWork.TestHelper.delete_remote_branch(origin, "main")

    File.cd!(project)
    assert {:ok, _} = Sync.run(["--dry-run"], :text)
    assert File.dir?(Path.join(project, "main"))
    assert File.dir?(feature_path)

    assert {:ok, _} = Sync.run(["--force"], :text)
    assert File.dir?(Path.join(project, "main"))
    refute File.dir?(feature_path)

    {_, stale_branch_status} =
      System.cmd(
        "git",
        ["show-ref", "--verify", "--quiet", "refs/heads/feature-stale"],
        cd: bare
      )

    assert stale_branch_status != 0

    {remaining_oid, 0} =
      System.cmd("git", ["rev-parse", "refs/heads/main^{commit}"], cd: bare)

    assert String.trim(remaining_oid) == String.trim(main_oid)
    assert File.read!(Path.join(project, "main/README.md")) == main_readme
    assert File.read!(Path.join(project, "main/feature-stale.txt")) == main_feature_file

    {_, 0} = System.cmd("git", ["show-ref", "--verify", "--quiet", "refs/tags/main"], cd: bare)
  end

  test "never prunes HEAD branch", %{tmp: tmp} do
    project = GitWork.TestHelper.create_gw_project(tmp)

    File.cd!(Path.join(project, "main"))

    # Sync should never touch main
    assert {:ok, _} = Sync.run([], :text)
    assert File.dir?(Path.join(project, "main"))
  end

  defp stale_worktrees(tmp, branches, merged) do
    project = GitWork.TestHelper.create_gw_project(tmp)
    origin = Path.join(tmp, "origin.git")
    bare = Path.join(project, ".bare")
    main = Path.join(project, "main")

    for branch <- branches do
      GitWork.TestHelper.create_remote_branch(origin, branch)
    end

    {_, 0} = System.cmd("git", ["fetch", "--all"], cd: bare)
    File.cd!(main)

    for branch <- branches do
      assert {:ok, _} = Checkout.run(["-b", branch], :text)
    end

    for branch <- merged do
      {_, 0} =
        System.cmd(
          "git",
          [
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@test.com",
            "merge",
            "--no-edit",
            branch
          ],
          cd: main
        )
    end

    for branch <- branches do
      GitWork.TestHelper.delete_remote_branch(origin, branch)
    end

    {project, bare}
  end

  defp assert_skip(output, branch, reason) do
    assert Enum.any?(String.split(output, "\n"), fn line ->
             String.contains?(line, "skipping '#{branch}'") and String.contains?(line, reason)
           end)
  end

  defp assert_branch(bare, branch, exists?) do
    {_, status} =
      System.cmd("git", ["show-ref", "--verify", "--quiet", "refs/heads/#{branch}"], cd: bare)

    assert status == if(exists?, do: 0, else: 1)
  end
end
