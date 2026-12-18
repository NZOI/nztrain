require "spec_helper"

RSpec.describe SchoolsController, type: :request do
  let(:admin) { FactoryBot.create(:admin) }
  # users_count has no default, and School#users.any? raises on nil, so
  # start from a school whose counter has been initialised.
  let!(:school) { FactoryBot.create(:school, users_count: 0) }

  before { sign_in(admin) }

  describe "DELETE /schools/:id" do
    context "when users belong to the school" do
      before { FactoryBot.create(:user, country_code: "NZ", school: school) }

      it "doesn't destroy the school" do
        expect { delete "/schools/#{school.id}", headers: {"HTTP_REFERER" => "/schools/#{school.id}/edit"} }
          .not_to change { School.count }
      end

      it "redirects back to the referring page" do
        delete "/schools/#{school.id}", headers: {"HTTP_REFERER" => "/schools/#{school.id}/edit"}
        expect(response).to redirect_to("/schools/#{school.id}/edit")
        expect(flash[:alert]).to match(/one or more users belong to it/)
      end

      it "redirects to the school when there is no referrer" do
        delete "/schools/#{school.id}"
        expect(response).to redirect_to(school_path(school))
      end
    end

    context "when contest relations belong to the school" do
      let!(:contest_relation) { FactoryBot.create(:contest_relation, school: school, user: FactoryBot.create(:user), contest: FactoryBot.create(:contest)) }

      it "redirects to the contest's contestants page" do
        expect { delete "/schools/#{school.id}" }.not_to change { School.count }
        expect(response).to redirect_to(contestants_contest_path(contest_relation.contest))
      end
    end

    context "when nothing belongs to the school" do
      it "destroys the school" do
        expect { delete "/schools/#{school.id}" }.to change { School.count }.by(-1)
        expect(response).to redirect_to(schools_url)
      end
    end
  end
end
