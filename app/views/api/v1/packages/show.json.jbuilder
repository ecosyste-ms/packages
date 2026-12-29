if params[:compact] == "true"
  json.partial! 'api/v1/packages/compact_package', package: @package
else
  json.partial! 'api/v1/packages/package', package: @package
end
