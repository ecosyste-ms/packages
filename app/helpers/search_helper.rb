module SearchHelper
  SEARCH_SORTS = {
    "Relevance" => "relevance",
    "Best ranked" => "rank",
    "Most dependent packages" => "dependent_packages_count",
    "Most dependent repositories" => "dependent_repos_count",
    "Most recently released" => "latest_release_published_at",
    "Newest packages" => "first_release_published_at",
    "Most downloads" => "downloads",
    "Most stars" => "stargazers_count",
    "Name (A–Z)" => "name"
  }.freeze

  RELEASE_LABELS = { "month" => "Past month", "year" => "Past year", "3years" => "Past three years" }.freeze

  def search_filter_label(key, value)
    case key
    when :critical then "Critical packages"
    when :released_within then "Last release · #{RELEASE_LABELS.fetch(value)}"
    else "#{key.capitalize} · #{value}"
    end
  end

  def search_sort_detail(row, sort)
    value = row[sort]
    return if value.nil? || sort == "name"

    case sort
    when "rank"
      "Top #{number_with_precision([value.to_f, 0.01].max, precision: 2, strip_insignificant_zeros: true)}% on this registry"
    when "latest_release_published_at" then "Latest release #{value.to_date.to_fs(:long)}"
    when "first_release_published_at" then "First release #{value.to_date.to_fs(:long)}"
    when "downloads" then [number_with_delimiter(value), "downloads", download_period(row["downloads_period"])].compact.join(" ")
    when "stargazers_count" then pluralize(number_with_delimiter(value), "star")
    when "dependent_repos_count" then pluralize(number_with_delimiter(value), "dependent repository", "dependent repositories")
    when "dependent_packages_count" then pluralize(number_with_delimiter(value), "dependent package")
    end
  end
end
