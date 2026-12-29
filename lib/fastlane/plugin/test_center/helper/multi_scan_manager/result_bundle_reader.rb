module TestCenter
  module Helper
    module MultiScanManager
      # Extends one Scan::Runner so that it reads the results from the bundle we told xcodebuild to
      # write.
      #
      # The bundle's path goes to xcodebuild through :xcargs, which scan does not look into: it
      # searches the derived data, finds nothing there and reports a build failure, even when every
      # test passed.
      module ResultBundleReader
        attr_accessor :result_bundle_path

        def trainer_test_results
          # Without a bundle scan's own search and its build failure are the right answer
          Scan.cache[:result_bundle_path] ||= result_bundle_path if result_bundle_path && File.exist?(result_bundle_path)
          super
        rescue FastlaneCore::Interface::FastlaneBuildFailure
          raise
        rescue StandardError => e
          # A stopped xcodebuild can leave a bundle nobody can read. As a build failure it still
          # gets the retry a batch without results is entitled to.
          FastlaneCore::UI.build_failure!("Could not read the test results in '#{result_bundle_path}': #{e.message}")
        end
      end
    end
  end
end
