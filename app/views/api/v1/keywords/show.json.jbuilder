json.partial! 'api/v1/keywords/keyword', keyword: [@keyword, @pagy.count]

json.packages do
  if params[:compact] == "true"
    json.array! @packages, partial: 'api/v1/packages/compact_package', as: :package
  else
    json.array! packages_for_rendering(@packages), partial: 'api/v1/packages/package', as: :package
  end
end

json.related_keywords do
  json.array! @related_keywords, partial: 'api/v1/keywords/keyword', as: :keyword
end