# Rail's sandbox images (docs/org-setup.md, step 4). Not applied from here: this file goes into DishBooks'
# .devops/terraform/shared/, beside rail.tf, which defines google_service_account.rail (the Rail VM's account) and
# google_project.main. It uses the gh-oidc module there too.
#
# Each project's repo builds its image on every push to main with Rail's reusable workflow
# (.github/workflows/project-sandbox-image.yaml in Dish-Books/rail) and pushes it here, as a service account of its own
# that it signs in as through Workload Identity Federation, with no key. Google takes GitHub's token only from a
# Dish-Books repo, on refs/heads/main, running a workflow of Dish-Books/rail's; each account is open to its one repo.

locals {
  # A GitHub repo whose main branch builds a Rail sandbox image => the image's name, which is the repo's own name in
  # lowercase unless the workflow's `image` input says otherwise. At most 21 characters, since its account's id is
  # rail-sbx-<name>. Dish-Books/rail also pushes rail-sandbox, the image every other one builds on.
  rail_sandbox_images = {
    "Dish-Books/rail" = "rail"
  }
}

resource "google_artifact_registry_repository" "rail_sandboxes" {
  location      = "us-central1"
  repository_id = "rail-sandboxes"
  format        = "DOCKER"
  description   = "Rail's sandbox image, and each project's built on it"

  # Every push to main pushes an image. A sandbox keeps the digest it started with for life, so keep a generous tail
  # of untagged ones: a task that has been open a month can still start its sandbox again.
  cleanup_policies {
    id     = "keep-recent"
    action = "KEEP"
    most_recent_versions {
      keep_count = 50
    }
  }

  cleanup_policies {
    id     = "drop-old-untagged"
    action = "DELETE"
    condition {
      tag_state  = "UNTAGGED"
      older_than = "7776000s" # 90 days
    }
  }
}

resource "google_service_account" "rail_sandbox_image" {
  for_each = local.rail_sandbox_images

  project      = google_project.main.project_id
  account_id   = "rail-sbx-${each.value}"
  display_name = "Rail sandbox image: ${each.key}"
}

module "rail_sandbox_images_oidc" {
  source            = "../modules/gh-oidc"
  project_id        = google_project.main.project_id
  pool_id           = "rail-sandbox-images"
  pool_display_name = "Rail sandbox images"
  provider_id       = "github"
  attribute_mapping = {
    "google.subject"             = "assertion.sub"
    "attribute.repository"       = "assertion.repository"
    "attribute.repository_owner" = "assertion.repository_owner"
    "attribute.ref"              = "assertion.ref"
    "attribute.job_workflow_ref" = "assertion.job_workflow_ref"
  }
  # The caller's ref is main's, whichever workflow pushed; and the job is one of Rail's workflows, so a repo's own
  # workflow can't push an image of whatever it likes as its account.
  attribute_condition = join(" && ", [
    "assertion.repository_owner == 'Dish-Books'",
    "assertion.ref == 'refs/heads/main'",
    "assertion.job_workflow_ref.startsWith('Dish-Books/rail/.github/workflows/')",
  ])
  sa_mapping = {
    for repo, image in local.rail_sandbox_images : image => {
      sa_name   = google_service_account.rail_sandbox_image[repo].id
      attribute = "attribute.repository/${repo}"
    }
  }
}

# Artifact Registry grants by repository, not by image, so each account could push any image here. The condition
# above keeps that to Rail's workflows on main, which push only the calling repo's own.
resource "google_artifact_registry_repository_iam_member" "rail_sandbox_image_writer" {
  for_each = local.rail_sandbox_images

  project    = google_artifact_registry_repository.rail_sandboxes.project
  location   = google_artifact_registry_repository.rail_sandboxes.location
  repository = google_artifact_registry_repository.rail_sandboxes.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.rail_sandbox_image[each.key].email}"
}

# Rail's VM pulls a project's image through its Docker, signed in as itself (Goth). A k8s host's nodes, or its
# workload identity, need the same reader role here.
resource "google_artifact_registry_repository_iam_member" "rail_sandbox_image_reader" {
  project    = google_artifact_registry_repository.rail_sandboxes.project
  location   = google_artifact_registry_repository.rail_sandboxes.location
  repository = google_artifact_registry_repository.rail_sandboxes.name
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.rail.email}"
}

output "rail_sandbox_images_provider" {
  description = "The workload_identity_provider Rail's image workflows sign in through."
  value       = module.rail_sandbox_images_oidc.provider_name
}
